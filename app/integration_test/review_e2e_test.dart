import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/review/review_controller.dart';
import 'package:feijian/src/features/review/review_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show ValueKey;
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑审片（5.36.0）：海报 → 拖进来马上开审 → 列表（每条的结论）→ 点开看细节 →
/// 一键修好 → 修完再审一遍；再拖一条，直接是细节。每一步截图。
///
/// flutter test integration_test/review_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
///
/// 默认用现做的测试视频；`--dart-define=FEIJIAN_REVIEW_FILES=a.mp4|b.mov` 换成真实的视频（口播的敏感说法要真人说话才查得出来），
/// `--dart-define=FEIJIAN_ASR_DIR=…/models/asr-v1` 借用已下载的识别模型。
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _files = String.fromEnvironment('FEIJIAN_REVIEW_FILES');

/// 已下载的识别模型（asr-v1 目录），给了就借来用，口播才查得了。
const _asr = String.fromEnvironment('FEIJIAN_ASR_DIR');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('审片：一批、一条', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final desktop = Directory(p.join(outDir.path, '桌面'))..createSync();
    if (_asr.isNotEmpty) {
      Directory(p.join(outDir.path, 'models')).createSync();
      Link(p.join(outDir.path, 'models', 'asr-v1')).createSync(_asr);
    }
    DesktopPaths.debugDesktopOverride = desktop.path;

    Future<void> capture(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      await capture(name);
    }

    Future<void> shotNow(String name) async {
      await tester.pump(const Duration(milliseconds: 100));
      await capture(name);
    }

    Future<void> until(bool Function() ok, {int seconds = 300}) async {
      for (var i = 0; i < seconds * 20 && !ok(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    final executor = engine.executor!;

    Future<String> media(String name, List<String> args) async {
      final out = p.join(outDir.path, 'in', name);
      await Directory(p.dirname(out)).create(recursive: true);
      final r = await executor.run(['-y', '-loglevel', 'error', ...args, out]);
      expect(r.ok, isTrue, reason: r.log);
      return out;
    }

    final real = _files.isNotEmpty;
    final List<String> files;
    if (real) {
      files = _files.split('|');
    } else {
      files = [
        // 开头 1 秒黑屏、声音太响、带抖音编号。
        await media('口播_太响.mp4', [
          '-filter_complex',
          'color=black:s=720x1280:r=30:d=1[a];testsrc2=s=720x1280:r=30:d=9[b];[a][b]concat=n=2:v=1:a=0[v];'
              "sine=f=440:d=10,volume='if(gte(t,1),8,0)':eval=frame[au]",
          '-map', '[v]', '-map', '[au]', //
          '-c:v', 'libx264', '-crf', '16', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
          '-metadata', 'comment=vid:v0200fg10000dboi2onog65uu06p7li0',
        ]),
        // 没问题的（lavfi 的 sine 默认只有 1/8 满幅，乘 1.6 约 -16 LUFS）。
        await media('干净.mp4', [
          '-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30:d=8', //
          '-f', 'lavfi', '-i', 'sine=f=1000:d=8,volume=1.6',
          '-c:v', 'libx264', '-crf', '16', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest',
        ]),
        // 声音偏小，开头 2 秒没声音。
        await media('小声.mp4', [
          '-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30:d=8', //
          '-f', 'lavfi', '-i', "sine=f=500:d=8,volume='if(gte(t,2),0.5,0)':eval=frame",
          '-c:v', 'libx264', '-crf', '16', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest',
        ]),
      ];
    }

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('审片'));
    await tester.pumpAndSettle();
    expect(find.text('拖入要发的视频，发之前替你查一遍'), findsOneWidget);
    await shot('review_1_idle');

    final page = tester.state<ReviewPageState>(find.byType(ReviewPage));
    final c = page.debugController;
    ReviewItem named(String n) => c.items.firstWhere((i) => i.name.startsWith(n));

    // 一批：面板马上弹出，一条一条审。
    var done = false;
    page.debugHandlePaths(files).whenComplete(() => done = true);
    await until(() => c.phase == ReviewPhase.reviewing && find.text('正在审片').evaluate().isNotEmpty);
    await until(() => c.doneCount >= 1 || c.phase == ReviewPhase.reviewed);
    await shotNow('review_2_reviewing');
    await until(() => c.phase == ReviewPhase.reviewed && !c.busy);
    await shot('review_3_list');
    if (!real) {
      expect(find.text('3 条审完了'), findsOneWidget);
      // 没下载识别模型时口播查不了，干净的那条写“口播没查”。
      expect(find.text(c.missingModel ? '口播没查' : '✓ 可以发'), findsOneWidget);
      final loud = named('口播_太响').issues.map((i) => i.kind);
      expect(loud, containsAll([ReviewKind.loud, ReviewKind.headBlack, ReviewKind.platformMark]));
      final quiet = named('小声').issues.map((i) => i.kind);
      expect(quiet, containsAll([ReviewKind.quiet, ReviewKind.headSilence]));
    }

    // 点开有问题最多的一条看细节。
    final worst = [...c.items]..sort((a, b) => (b.issues.length).compareTo(a.issues.length));
    await tester.tap(find.byKey(ValueKey('review-row-${worst.first.path}')));
    await shot('review_4_detail');
    if (real) {
      // 有口播敏感说法的也截一张。
      final words = c.items.where((i) => i.issues.any((x) => x.kind == ReviewKind.words)).firstOrNull;
      if (words != null && words != worst.first) {
        await tester.tap(find.byIcon(Icons.chevron_left_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('review-row-${words.path}')));
        await shot('review_4b_words');
      }
    }
    await tester.tap(find.byIcon(Icons.chevron_left_rounded));
    await tester.pumpAndSettle();

    // 一键修好，修完再审一遍。
    final count = c.fixCount;
    expect(count, greaterThan(0));
    await tester.tap(find.byKey(const ValueKey('review-fix')));
    await until(() => c.fixing);
    await until(() => c.items.any((i) => i.fixStage == ReviewFixStage.fixing || i.fixStage == ReviewFixStage.done));
    await shotNow('review_5_fixing');
    await until(() => c.phase == ReviewPhase.fixed, seconds: 900);
    await shot('review_6_fixed');
    final outs = desktop.listSync().whereType<File>().map((f) => p.basename(f.path)).toList();
    expect(outs, everyElement(contains('_审过')));
    expect(outs.length, c.items.where((i) => i.output != null).length);
    if (!real) {
      expect(outs, unorderedEquals(['口播_太响_审过.mp4', '小声_审过.mp4']));
      expect(named('口播_太响').after!.fixCount, 0, reason: '修完再审没有能修的了');
      final fixed = await executor.probe(p.join(desktop.path, '口播_太响_审过.mp4'));
      expect(fixed.tags.containsKey('comment'), isFalse);
      expect(fixed.duration!.inMilliseconds, closeTo(9000, 200));
    }

    // 关掉面板，再拖一条：直接是细节。
    await tester.tap(find.byTooltip('关闭（Esc）').first);
    await until(() => done);
    await tester.pumpAndSettle();
    done = false;
    page.debugHandlePaths([real ? files.last : files.last]).whenComplete(() => done = true);
    await until(() => c.phase == ReviewPhase.reviewed && !c.busy);
    await shot('review_7_single');
    expect(find.byIcon(Icons.chevron_left_rounded), findsNothing, reason: '一条时没有列表可回');
    await tester.tap(find.byTooltip('关闭（Esc）').first);
    await until(() => done);
    await tester.pumpAndSettle();
  }, timeout: const Timeout(Duration(minutes: 20)));
}

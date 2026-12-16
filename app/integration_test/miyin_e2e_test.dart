import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/features/miyin/miyin_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/sound/sound_models.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/drop_sheet.dart';
import 'package:feijian/src/shell/welcome_waves.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

/// 在真实的桌面 App 里走一遍：欢迎页 → 觅音（拖入 → 选择框）→ 提取音频 → 音量统一 → 降噪 → 人声分离
/// （后两个真的下载模型、真的跑）。
/// 每一步截图到输出目录。
///
/// flutter test integration_test/miyin_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/带噪音的口播.mp4 \
///   --dart-define=FEIJIAN_E2E_AUDIO=/path/to/太轻的录音.wav \
///   --dart-define=FEIJIAN_E2E_MIX=/path/to/带配乐的口播.mp4 \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
///
/// 不给 FEIJIAN_E2E_AUDIO 时只跑到提取音频，不给 FEIJIAN_E2E_MIX 时不跑人声分离。模型下载到输出目录的 models/ 下（要联网）。
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _audio = String.fromEnvironment('FEIJIAN_E2E_AUDIO');
const _mix = String.fromEnvironment('FEIJIAN_E2E_MIX');

/// 已经下好的声音模型目录（可选）：给了就不再下载，跳过下载框那几张截图。
const _models = String.fromEnvironment('FEIJIAN_E2E_MODELS');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  // 欢迎页的浪停住不动，不然 pumpAndSettle 会一直等。
  WelcomeWaves.still = true;
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('觅音：提取音频、音量统一、降噪、人声分离', (tester) async {
    expect(_video, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_VIDEO');
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.debugDesktopOverride = outDir.path;
    // 设置写到输出目录里的新文件：存放位置和转换页共用，不能动本机真实的设置。
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    DesktopPaths.suppressAutoReveal = true;

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      // 根图层已经是物理像素坐标。
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    /// 正在处理时截图：转圈的动画不会停，不能等画面静止。
    Future<void> shotNow(String name) async {
      await tester.pump(const Duration(milliseconds: 100));
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    // 窗口：设计尺寸与 4.0 一致的 520×590，按 kUiScale 缩放显示；普通窗口，不置顶。
    await DesktopWindow.setUp();
    final window = WindowManager.instance.getCurrent()!;
    expect(window.contentSize.toSize(), scaledWindowSize());
    expect(window.isAlwaysOnTop, isFalse);
    expect(window.isResizable, isFalse);

    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    expect(engine.executor!.description, startsWith('内置'));

    // 1. 欢迎页
    await tester.pumpWidget(FeijianApp(engine: engine));
    expect(find.text('愿天下小白享受黑科技的快乐'), findsOneWidget);
    await shot('1_welcome');
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();

    // 2. 主界面默认是分割（与 4.0 相同），切到觅音
    await tester.tap(find.text('觅音'));
    await tester.pumpAndSettle();
    expect(find.text('0%'), findsOneWidget);
    await shot('2_miyin_extract');

    Future<void> waitForJobs() async {
      for (var i = 0; i < 600; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        final queue = engine.queue!;
        if (queue.jobs.isNotEmpty && !queue.isBusy) return;
      }
      fail('任务超时');
    }

    Future<void> pumpFor(Duration d) async {
      for (var t = Duration.zero; t < d; t += const Duration(milliseconds: 100)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> waitUntil(bool Function() ready, String what, {int seconds = 120}) async {
      for (var i = 0; i < seconds * 10; i++) {
        if (ready()) return;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      fail('$what 超时');
    }

    /// 处理面板：点一下（进第二步）。
    Future<void> choose(String title) async {
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
    }

    /// 处理面板：点了就开始（不等动画停，处理中的进度条一直在动）。
    Future<void> start(String title) async {
      await tester.tap(find.text(title));
      await pumpFor(const Duration(milliseconds: 300));
    }

    // 3. 拖入视频：弹出处理面板，选“提取音频” → 第二步选 MP3
    final page = tester.state<MiyinPageState>(find.byType(MiyinPage));
    var handling = page.debugHandlePaths([_video]);
    await waitUntil(() => find.byType(DropSheet).evaluate().isNotEmpty, '处理面板');
    await shot('3_sound_dialog_video');
    await choose('提取音频');
    await shot('3b_extract_formats');
    await start('MP3');
    await pumpFor(const Duration(milliseconds: 300));
    await handling;
    await waitForJobs();
    final wav = p.join(outDir.path, '${p.basenameWithoutExtension(_video)}.mp3');
    expect(engine.queue!.jobs.single.status, JobStatus.succeeded, reason: engine.queue!.jobs.single.error);
    final wavProbe = await engine.executor!.probe(wav);
    expect(wavProbe.hasAudio, isTrue);
    await tester.pumpAndSettle();
    expect(find.text('100%'), findsOneWidget);

    if (_audio.isNotEmpty) {
      final exec = engine.executor!;
      Future<LoudnessStats> measure(String path) async =>
          parseLoudness((await exec.run(loudnessMeasureArgs(path))).log)!;
      final sound = page.debugSound;

      // 6. 只拖音频：提取音频点不了；选“音量统一”
      handling = page.debugHandlePaths([_audio]);
      await waitUntil(() => find.byType(DropSheet).evaluate().isNotEmpty, '处理面板');
      await shot('9_sound_dialog_audio');
      expect(find.text('要拖进视频'), findsOneWidget);
      await start('音量统一');
      await pumpFor(const Duration(milliseconds: 300));
      await handling;
      await pumpFor(const Duration(milliseconds: 500));
      await shot('11_loudness_done');
      final levelled = p.join(outDir.path, '${p.basenameWithoutExtension(_audio)}_音量统一${p.extension(_audio)}');
      final before = await measure(_audio), after = await measure(levelled);
      debugPrint('音量统一：${before.integrated} → ${after.integrated} LUFS，峰值 ${after.truePeak}');
      expect(after.integrated, closeTo(loudnessTarget, 1));

      // 7. 视频降噪：第一次要下载模型
      SoundModels.instance = SoundModels(root: _models.isNotEmpty ? _models : p.join(outDir.path, 'models'));
      handling = page.debugHandlePaths([_video]);
      await waitUntil(() => find.byType(DropSheet).evaluate().isNotEmpty, '处理面板');
      await start('降噪');
      if (_models.isEmpty) {
        await waitUntil(() => find.text('开始下载').evaluate().isNotEmpty, '下载提示');
        await pumpFor(const Duration(milliseconds: 300));
        await shot('12_denoise_model_intro');
        await tester.tap(find.text('开始下载'));
        await waitUntil(() => find.textContaining('正在下载').evaluate().isNotEmpty || sound.busy, '开始下载');
        await shot('13_denoise_model_downloading');
      }
      await waitUntil(() => sound.busy, '模型下载', seconds: 300);
      expect(SoundModels.instance.denoiseReady, isTrue);
      final watch = Stopwatch()..start();
      await pumpFor(const Duration(milliseconds: 1500));
      await shotNow('14_denoise_busy');
      await waitUntil(() => !sound.busy, '降噪', seconds: 600);
      watch.stop();
      await handling;
      await pumpFor(const Duration(milliseconds: 500));
      await shot('15_denoise_done');
      final clean = p.join(outDir.path, '${p.basenameWithoutExtension(_video)}_降噪${p.extension(_video)}');
      final src = await exec.probe(_video), out = await exec.probe(clean);
      debugPrint('降噪：${src.duration!.inSeconds} 秒的视频用了 ${watch.elapsedMilliseconds / 1000} 秒');
      expect((out.hasVideo, out.width, out.height, out.videoCodec), (true, src.width, src.height, src.videoCodec));
      expect(out.duration!.inMilliseconds, closeTo(src.duration!.inMilliseconds, 100));
      // 样片开头 3 秒只有噪音：降噪后应该安静得多。
      Future<double> noiseFloor(String path) async {
        final r = await exec.run([
          '-hide_banner',
          '-i',
          path,
          '-t',
          '2.5',
          '-vn',
          '-af',
          'volumedetect',
          '-f',
          'null',
          '-',
        ]);
        return double.parse(RegExp(r'mean_volume: (-?[\d.]+) dB').firstMatch(r.log)!.group(1)!);
      }

      final noisy = await noiseFloor(_video), quiet = await noiseFloor(clean);
      debugPrint('开头的噪音：$noisy dB → $quiet dB');
      expect(quiet, lessThan(noisy - 15));
      expect(Directory(outDir.path).listSync().where((e) => p.basename(e.path).startsWith('feijian_sound_')), isEmpty);

      // 8. 人声分离：第一次要下载模型（约 64MB）
      if (_mix.isNotEmpty) {
        handling = page.debugHandlePaths([_mix]);
        await waitUntil(() => find.byType(DropSheet).evaluate().isNotEmpty, '处理面板');
        await choose('人声分离');
        await shot('16a_separate_keep');
        await start('两份都要');
        if (_models.isEmpty) {
          await waitUntil(() => find.text('开始下载').evaluate().isNotEmpty, '下载提示');
          await pumpFor(const Duration(milliseconds: 300));
          await shot('16_separate_model_intro');
          await tester.tap(find.text('开始下载'));
        }
        await waitUntil(() => sound.busy, '模型下载', seconds: 600);
        expect(SoundModels.instance.separateReady, isTrue);
        final timer = Stopwatch()..start();
        await shotNow('17_separate_busy');
        await waitUntil(() => !sound.busy, '人声分离', seconds: 600);
        timer.stop();
        await handling;
        await pumpFor(const Duration(milliseconds: 500));
        await shot('18_separate_done');
        final mix = await exec.probe(_mix);
        debugPrint('人声分离：${mix.duration!.inSeconds} 秒的视频用了 ${timer.elapsedMilliseconds / 1000} 秒');
        final name = p.basenameWithoutExtension(_mix);
        for (final part in ['人声', '伴奏']) {
          final wav = p.join(outDir.path, '${name}_$part.wav');
          final probe = await exec.probe(wav);
          expect((probe.audioChannels, probe.audioSampleRate), (2, 44100));
          expect(probe.duration!.inMilliseconds, closeTo(mix.duration!.inMilliseconds, 100));
          // 开头结尾或接缝处如果有爆音，会顶到满幅（0 dB）。
          final r = await exec.run(['-hide_banner', '-i', wav, '-af', 'volumedetect', '-f', 'null', '-']);
          final peak = double.parse(RegExp(r'max_volume: (-?[\d.]+) dB').firstMatch(r.log)!.group(1)!);
          debugPrint('$part 的峰值：$peak dB');
          expect(peak, lessThan(-0.5));
        }

        // 9. 只要人声，存到选的文件夹（和转换页共用）：只出一个人声文件。
        final chosen = Directory(p.join(outDir.path, '剪辑素材', '导出'))..createSync(recursive: true);
        await tester.runAsync(() => ConvertOutput.choose(chosen.path));
        handling = page.debugHandlePaths([_mix]);
        await waitUntil(() => find.byType(DropSheet).evaluate().isNotEmpty, '处理面板');
        expect(find.text('剪辑素材 › 导出'), findsOneWidget);
        await choose('人声分离');
        await start('只要人声');
        await waitUntil(() => sound.busy, '开始分离');
        await waitUntil(() => !sound.busy, '人声分离', seconds: 600);
        await handling;
        await pumpFor(const Duration(milliseconds: 500));
        await shot('19_vocals_only_done');
        expect(chosen.listSync().map((e) => p.basename(e.path)), ['${name}_人声.wav']);
        await tester.runAsync(ConvertOutput.reset);
      }
    }

    // 5. 未迁移模块的占位页（有海报）
    await tester.tap(find.text('字幕'));
    await shot('6_placeholder');
    await tester.tap(find.text('加壳'));
    await shot('7_placeholder_portrait');
    await tester.tap(find.text('混剪'));
    await shot('8_placeholder_text');
  }, timeout: const Timeout(Duration(minutes: 20)));
}

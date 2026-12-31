import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/subtitle/subtitle_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/model_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/widgets/fj_widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' show Navigator;
import 'package:path/path.dart' as p;

import 'speech.dart';

/// 在真实桌面 App 里跑字幕：用系统自带中文语音合成一段话，走随包 ffmpeg 预处理 + 本机识别（不联网）。
/// 需要已下载好的识别模型目录（应用里下载后在设置目录的 models/asr-v1）。
///
/// flutter test integration_test/subtitle_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir \
///   --dart-define=FEIJIAN_ASR_MODELS=/path/to/models/asr-v1
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _models = String.fromEnvironment('FEIJIAN_ASR_MODELS');

/// 选填：一条真实口播的声音和它的口播稿，用来跑“对稿”并截图。
///   --dart-define=FEIJIAN_ASR_AUDIO=/path/to/口播.wav --dart-define=FEIJIAN_ASR_SCRIPT=/path/to/口播稿.md
const _audio = String.fromEnvironment('FEIJIAN_ASR_AUDIO');
const _script = String.fromEnvironment('FEIJIAN_ASR_SCRIPT');

/// 选填：codex / claude / gemini，用本机命令行助手真跑一次 AI 校对。
const _aiCli = String.fromEnvironment('FEIJIAN_AI_CLI');

/// 选填：一条公开视频的链接（或分享文案），真的联网跑一次“下载”和“提取文案”。
const _url = String.fromEnvironment('FEIJIAN_E2E_URL');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('字幕：本地音频识别导出 SRT + TXT', (tester) async {
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    expect(_models, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_ASR_MODELS');
    AsrModels.instance = AsrModels(root: _models);
    await AsrModels.instance.installBundled();
    expect(AsrModels.instance.ready, isTrue, reason: '模型目录不完整：$_models');
    final saveDir = p.join(outDir.path, '字幕保存');
    Directory(saveDir).createSync(recursive: true);
    await ConvertOutput.choose(saveDir);

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);

    // 合成语音 → m4a（字幕页支持的格式）
    const sentence = '大家好，我是非哥，今天教大家用非剪提取字幕。';
    final speech = await synthesizeSpeech(sentence, outDir, macVoice: 'Eddy (中文（中国大陆）)');
    final m4a = p.join(outDir.path, '非剪语音.m4a');
    final conv = await engine.executor!.run(['-y', '-i', speech, '-c:a', 'aac', m4a]);
    expect(conv.ok, isTrue, reason: conv.log);

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('字幕'));
    await tester.pumpAndSettle();
    expect(find.text('提取文案'), findsOneWidget);
    await shot('subtitle_1_idle');
    // Final Cut 字幕：默认关，点开后多出一份 .fcpxml（只有 Mac 有这个开关）。
    if (Platform.isMacOS) {
      await tester.tap(find.byType(FjToggle));
      await tester.pumpAndSettle();
      await shot('subtitle_1b_final_cut');
    }

    final page = tester.state<SubtitlePageState>(find.byType(SubtitlePage));
    final pending = page.debugRecognize(m4a);
    for (var i = 0; i < 1200 && !page.debugController.recognizing; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    for (var i = 0; i < 1200 && page.debugController.recognizing; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await pending;
    await shot('subtitle_2_done');
    expect(find.text('100% - 处理完成'), findsOneWidget);

    final exportDir = Directory(saveDir).listSync().whereType<Directory>().single;
    expect(p.basename(exportDir.path), startsWith('非丨已提取_'));
    final srt = File(p.join(exportDir.path, '非剪语音.srt')).readAsStringSync();
    final txt = File(p.join(exportDir.path, '非剪语音.txt')).readAsStringSync();
    // ignore: avoid_print
    print('识别结果：$txt');
    expect(srt, startsWith('1\n00:00:0'));
    expect(srt, contains(' --> '));
    if (Platform.isMacOS) {
      final xml = File(p.join(exportDir.path, '非剪语音.fcpxml')).readAsStringSync();
      expect(xml, contains('width="1920" height="1080"'), reason: '纯音频按横屏 1080');
      expect('<title '.allMatches(xml).length, ' --> '.allMatches(srt).length);
    }
    expect(txt, contains('字幕'));

    await tester.tap(find.text('小贴士'));
    await shot('subtitle_3_tips');
    await tester.tap(find.text('好的'));
    await tester.pumpAndSettle();

    // 校对设置：空的样子 → 填上常用词 → 保存。
    await tester.tap(find.text('校对'));
    await tester.pumpAndSettle();
    await shot('subtitle_6_proofread_empty');
    await tester.enterText(find.byKey(const Key('proofread-words')), '分剪、飞剪=非剪\n辉哥=非哥');
    await tester.pump(const Duration(milliseconds: 300));
    if (_aiCli.isNotEmpty) {
      // 用本机命令行助手真跑 AI 校对。
      await page.debugController.models.save(ModelConfig(provider: ModelProvider.byId(_aiCli)!));
      await page.debugController.proofread.setAiEnabled(true);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await page.debugController.proofread.setWordsText('分剪、飞剪=非剪\n辉哥=非哥');
      await tester.tap(find.text('校对'));
      await tester.pumpAndSettle();
    }
    await shot('subtitle_7_proofread_filled');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(page.debugController.proofread.table.corrections, {'分剪': '非剪', '飞剪': '非剪', '辉哥': '非哥'});

    // 对稿：先拖口播稿（海报上出现标签），再拖声音。
    if (_audio.isNotEmpty && _script.isNotEmpty) {
      if (_script != '-') await page.debugDrop([_script]);
      await tester.pump(const Duration(milliseconds: 400));
      await shot('subtitle_4_script');
      if (_script != '-') expect(find.textContaining('口播稿：'), findsOneWidget);
      final job = page.debugDrop([_audio]);
      for (var i = 0; i < 1200 && !page.debugController.recognizing; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      for (var i = 0; i < 6000 && page.debugController.recognizing; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await job;
      await shot('subtitle_5_script_done');
      expect(find.textContaining('处错字'), findsOneWidget);
      expect(find.textContaining('口播稿：'), findsNothing, reason: '用完清掉');
      final dirs = Directory(saveDir).listSync().whereType<Directory>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      final record = dirs.last.listSync().whereType<File>().firstWhere((f) => f.path.endsWith('-校对记录.txt'));
      // ignore: avoid_print
      print(record.readAsStringSync());
    }

    // 联网：下载 → 提取文案（下载到临时目录 → 本机识别 → 存 srt + txt，文案进剪贴板）。
    if (_url.isNotEmpty) {
      Future<void> run(String name, Future<void> Function() start, bool Function() busy) async {
        var finished = false;
        final sw = Stopwatch()..start();
        final job = start().whenComplete(() => finished = true);
        for (var i = 0; i < 600 && !busy() && !finished; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        for (var i = 0; i < 6000 && busy(); i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        // ignore: avoid_print
        print('$name 用了 ${sw.elapsed.inSeconds} 秒');
        await tester.pump(const Duration(milliseconds: 600));
        await shot(name);
        // 结果对话框：关掉它，流程才算结束。
        for (var i = 0; i < 100 && !finished; i++) {
          final nav = Navigator.of(tester.element(find.byType(SubtitlePage)), rootNavigator: true);
          if (nav.canPop()) nav.pop();
          await tester.pump(const Duration(milliseconds: 100));
        }
        await job;
      }

      final c = page.debugController;
      final before = Directory(saveDir).listSync(recursive: true).map((e) => e.path).toSet();
      await run('subtitle_8_download', () => page.debugDownload(_url), () => c.downloading);
      await run('subtitle_9_extract', () => page.debugExtract(_url), () => c.extracting);
      for (final f in Directory(saveDir).listSync(recursive: true).whereType<File>()) {
        if (before.contains(f.path)) continue;
        // ignore: avoid_print
        print('新文件：${p.relative(f.path, from: saveDir)}（${(f.lengthSync() / 1024).round()} KB）');
        if (f.path.endsWith('.txt') && !f.path.contains('校对记录')) {
          final text = f.readAsStringSync();
          // ignore: avoid_print
          print('文案开头：${text.length > 200 ? text.substring(0, 200) : text}');
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 15)));
}

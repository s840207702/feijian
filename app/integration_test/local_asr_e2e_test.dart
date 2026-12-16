import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/asr/local_asr.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/app_shell.dart';
import 'package:feijian/src/widgets/asr_model_dialog.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑本地识别（原生库 + 后台 isolate）。需要已下载好的模型目录和一段 16k 单声道 PCM：
///
/// flutter test integration_test/local_asr_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_ASR_MODELS=/path/to/models/asr-v1 --dart-define=FEIJIAN_ASR_PCM=/path/to/voice.pcm \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
///
/// 第二个用例给“下载识别模型”对话框的三种状态截图（不真的下载：用本机的测试服务器，公开地址一律连不上）。
const _models = String.fromEnvironment('FEIJIAN_ASR_MODELS');
const _pcm = String.fromEnvironment('FEIJIAN_ASR_PCM');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('本地识别：出逐字时间、标点断句、数字转写', (tester) async {
    expect(_models, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_ASR_MODELS');
    expect(_pcm, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_ASR_PCM');
    final models = AsrModels(root: _models);
    await models.installBundled();
    expect(models.ready, isTrue, reason: '模型目录不完整：${models.root}');

    final progress = <double>[];
    final sw = Stopwatch()..start();
    final duration = File(_pcm).lengthSync() / 2 / 16000;
    final t = await LocalAsr(models).transcribe(_pcm, duration: duration, onProgress: progress.add);
    sw.stop();
    // ignore: avoid_print
    print('识别 ${duration.toStringAsFixed(0)} 秒音频用了 ${sw.elapsedMilliseconds} 毫秒，${t.lines.length} 句');
    for (final l in t.lines.take(12)) {
      // ignore: avoid_print
      print('${clock(l.start)} ${l.text}');
    }
    expect(t.lines, isNotEmpty);
    expect(t.hasWords, isTrue);
    expect(progress, isNotEmpty);
    for (final l in t.lines) {
      expect(l.words, isNotEmpty);
      expect(l.start, lessThanOrEqualTo(l.end));
      expect(displayWidth(l.text), lessThanOrEqualTo(15));
    }

    // 取消：马上停下并抛出 AsrCancelled
    var cancel = false;
    final f = LocalAsr(models).transcribe(_pcm, duration: duration, isCancelled: () => cancel);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    cancel = true;
    await expectLater(f, throwsA(isA<AsrCancelled>()));
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('下载识别模型对话框：说明、下载中、失败', (tester) async {
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out)..createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final root = await Directory.systemTemp.createTemp('feijian_asr_dialog');
    final server = await HttpServer.bind('127.0.0.1', 0);
    var hang = true;
    server.listen((r) async {
      if (hang) {
        // 发一部分就停住：进度条停在中间
        r.response.contentLength = 243371218;
        for (var i = 0; i < 40; i++) {
          r.response.add(List.filled(1024 * 1024, 0));
        }
        await r.response.flush();
      } else {
        r.response.statusCode = 404;
        await r.response.close();
      }
    });
    HttpClient offline() => HttpClient()..findProxy = (u) => u.host == '127.0.0.1' ? 'DIRECT' : 'PROXY 127.0.0.1:1';
    final models = AsrModels(root: root.path, httpClient: offline, mirrors: ['http://127.0.0.1:${server.port}/asr-v1']);

    Future<void> shot(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> pumpFor(Duration d) async {
      for (var t = Duration.zero; t < d; t += const Duration(milliseconds: 100)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    try {
      await DesktopWindow.setUp();
      final engine = await EngineService.create();
      await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('字幕'));
      await tester.pumpAndSettle();

      var result = ensureAsrModels(tester.element(find.byType(AppShell)), models: models);
      await pumpFor(const Duration(milliseconds: 500));
      await shot('asr_1_intro');
      await tester.tap(find.text('开始下载'));
      for (var i = 0; i < 100 && find.textContaining('正在下载 40MB').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      await pumpFor(const Duration(milliseconds: 300));
      await shot('asr_2_downloading');
      await tester.tap(find.text('取消下载'));
      for (var i = 0; i < 30 && find.text('取消下载').evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(await result, isFalse);

      hang = false;
      result = ensureAsrModels(tester.element(find.byType(AppShell)), models: models);
      await pumpFor(const Duration(milliseconds: 500));
      await tester.tap(find.text('开始下载'));
      for (var i = 0; i < 100 && find.text('重试').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      await pumpFor(const Duration(milliseconds: 300));
      await shot('asr_3_failed');
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(await result, isFalse);
    } finally {
      await server.close(force: true);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/app_update.dart';
import 'package:feijian/src/services/app_updater.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/welcome_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 检查更新的界面截图：欢迎页（没新版时右上角是空的）、有新版、更新窗口的每一种样子、必须更新。
/// 不上网：用存下的检查结果，安装包从本机的假网站慢慢发。
///
/// flutter test integration_test/update_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('检查更新截图', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final settings = AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 10),
      );
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    // 假网站：先发 42%，等 [more] 完成再断开（没下载下来）。
    const total = 57 * 1024 * 1024;
    var more = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..bufferOutput = false
        ..contentLength = total;
      final socket = await req.response.detachSocket();
      socket.add(List.filled(total * 42 ~/ 100 + 1000, 0));
      await socket.flush();
      await more.future;
      socket.destroy();
    });
    addTearDown(() => server.close(force: true));

    Future<void> withCache({
      required String latest,
      String? min,
      List<String> notes = const [],
      bool package = true,
    }) async {
      await settings.setString(
        'update.cache',
        jsonEncode({
          'format': 'feijian-version/0.1',
          'latest': latest,
          'minSupported': ?min,
          'download': AppUpdate.downloadPage,
          'notes': notes,
          if (package)
            'platforms': {
              'macos': {
                'package': {'url': 'http://127.0.0.1:${server.port}/x.zip', 'size': total, 'sha256': 'a' * 64},
              },
            },
        }),
      );
      await settings.setString('update.checkedAt', DateTime.now().toIso8601String());
      final u = AppUpdate(
        currentVersion: '5.5.0',
        platform: 'macos',
        settings: settings,
        url: 'http://127.0.0.1:${server.port}/v.json',
      );
      await u.checkOnLaunch();
      AppUpdate.instance = u;
      AppUpdater.instance = AppUpdater(
        u,
        target: InstallTarget(p.join(outDir.path, '假的非剪')),
        staging: Directory(p.join(outDir.path, '放新版')),
      );
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    var run = 0;
    Future<void> launch() async {
      await tester.pumpWidget(FeijianApp(key: ValueKey(run++), engine: engine));
      await tester.pumpAndSettle();
    }

    await withCache(latest: '5.5.0');
    await launch();
    expect(find.textContaining('5.5.0'), findsNothing, reason: '没有新版：右上角是空的');
    await shot('21_welcome_version');

    await withCache(latest: '5.6.0', notes: ['新增“检查更新”：欢迎页右上角能看到有没有新版', '封面页的模型按钮不再把名字截断', '修好 Windows 上拖进文件夹偶尔没反应']);
    await launch();
    expect(find.text('新版本 5.6.0'), findsOneWidget);
    await shot('21b_welcome_new');
    await tester.tap(find.text('新版本 5.6.0'));
    await shot('21c_update_dialog');
    await tester.tap(find.text('更新'));
    final updater = AppUpdater.instance!;
    while (updater.percent < 42) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await shot('21e_update_downloading');
    await tester.tap(find.text('后台下载'));
    await tester.pumpAndSettle();
    expect(find.byType(WelcomeScreen), findsOneWidget);
    await shot('21f_welcome_downloading');
    await tester.tap(find.text('正在下载 42%'));
    await tester.pumpAndSettle();
    more.complete();
    while (updater.phase == UpdatePhase.downloading) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await shot('21g_update_failed');
    expect(find.text('没下载下来'), findsOneWidget);
    expect(find.text('网络断了。现在的版本照常能用。'), findsOneWidget);
    more = Completer();

    // 下好了：放一份假的新版，像重新打开软件那样认出来。
    final fake = p.join(updater.staging.path, '5.6.0', 'feijian.app');
    for (final f in ['Contents/MacOS/feijian', 'feijian.exe', 'data/app.so']) {
      File(p.join(fake, f)).createSync(recursive: true);
    }
    File(p.join(updater.staging.path, 'ready.json'))
        .writeAsStringSync(jsonEncode({'version': '5.6.0', 'root': p.join('5.6.0', 'feijian.app')}));
    await updater.restore();
    await shot('21h_update_ready');
    expect(find.text('5.6.0 下好了'), findsOneWidget);
    await tester.tap(find.text('退出时再换'));
    await shot('21i_welcome_ready');
    expect(find.text('下好了，退出时换'), findsOneWidget);

    await withCache(latest: '5.6.0', notes: ['没有能一键更新的安装包'], package: false);
    await launch();
    await tester.tap(find.text('新版本 5.6.0'));
    await shot('21j_update_web');
    expect(find.text('去下载'), findsOneWidget);
    await tester.tap(find.text('以后再说'));
    await tester.pumpAndSettle();

    await withCache(latest: '5.6.0', min: '5.6.0', notes: ['字幕识别换了新接口，旧版已经识别不了']);
    await launch();
    expect(find.text('有新版本 5.6.0'), findsOneWidget, reason: '必须更新时自动弹出');
    await shot('21d_update_must');
    await tester.tap(find.text('以后再说'));
    await tester.pumpAndSettle();
  });
}

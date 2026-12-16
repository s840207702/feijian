import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/widgets/model_settings_dialog.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/shell/app_shell.dart';
import 'package:feijian/src/services/cli_probe.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/model_settings.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// “用我的订阅”的引导截图：模拟一台什么都没装的新电脑，一步步装好、登录好。不真的装、不真的登录。
///
/// flutter test integration_test/model_setup_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

class _FakeProbe extends CliProbe {
  final paths = <CliAgentKind, String?>{};
  final logins = <CliAgentKind, CliLogin>{};
  final opened = <String>[];

  @override
  Future<String?> locate(CliAgentKind kind) async => paths[kind];

  @override
  Future<CliLogin> loginState(CliAgentKind kind, String executable) async => logins[kind] ?? CliLogin.unknown;

  @override
  Future<bool> openInstallGuide(CliAgentKind kind) async {
    opened.add('安装 ${kind.name}');
    return true;
  }

  @override
  Future<bool> openLogin(CliAgentKind kind, String executable) async {
    opened.add('登录 ${kind.name}');
    return true;
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('新电脑接通订阅：没装 → 装好没登录 → 登录好', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final probe = CliProbe.instance = _FakeProbe();

    Future<void> shot(String name) async {
      await tester.pump(const Duration(milliseconds: 500));
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    /// 等对话框自己重新检查一遍（每 4 秒一次）。
    Future<void> waitRecheck() async {
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 600));
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byType(AppShell));

    // 什么都没装：默认停在“用 API key”。
    final result = showModelSettingsDialog(ctx, ModelSettings());
    await tester.pump(const Duration(seconds: 1));
    await shot('1_new_user_default');
    expect(find.text('用 API key'), findsOneWidget);

    // 想用订阅：三家都“还没安装”，下面是第 1 步。
    await tester.tap(find.text('用我的订阅'));
    await tester.pump(const Duration(milliseconds: 600));
    await shot('2_step1_install');
    expect(find.text('还没安装'), findsNWidgets(3));
    expect(find.text('第 1 步 · 安装 Codex'), findsOneWidget);

    // 没装就点保存：不报错，把这一步标出来。
    await tester.tap(find.text('保存'));
    await tester.pump(const Duration(milliseconds: 500));
    await shot('3_step1_nudge');
    expect(find.text('先安装 Codex'), findsOneWidget);

    await tester.tap(find.text('安装说明'));
    await tester.pump();
    expect(probe.opened, ['安装 codex']);

    // 装好了（还没登录）：不用点什么，自己进到第 2 步。
    probe.paths[CliAgentKind.codex] = '/opt/homebrew/bin/codex';
    probe.logins[CliAgentKind.codex] = CliLogin.loggedOut;
    await waitRecheck();
    await shot('4_step2_login');
    expect(find.text('还没登录'), findsOneWidget);
    expect(find.text('第 2 步 · 登录你的 ChatGPT 账号'), findsOneWidget);

    await tester.tap(find.text('去登录'));
    await tester.pump(const Duration(milliseconds: 500));
    await shot('5_step2_waiting');
    expect(probe.opened.last, '登录 codex');
    expect(find.text('重新打开'), findsOneWidget);

    // 登录好了：自己打勾，可以保存。
    probe.logins[CliAgentKind.codex] = CliLogin.loggedIn;
    await waitRecheck();
    await shot('6_ready');
    expect(find.text('✓ 可以用'), findsOneWidget);
    expect(find.text('去登录'), findsNothing);

    // Gemini 查不了登录状态：装了就让选，说明里提醒先测试。
    probe.paths[CliAgentKind.gemini] = '/opt/homebrew/bin/gemini';
    await tester.tap(find.text('Gemini'));
    await waitRecheck();
    await shot('7_gemini_unknown');
    expect(find.text('✓ 已安装'), findsOneWidget);
    expect(find.textContaining('第一次用先点“测试连接”'), findsOneWidget);

    await tester.tap(find.text('ChatGPT'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((await result)!.provider, ModelProvider.codex);
  });
}

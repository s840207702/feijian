import 'dart:io';

import 'package:feijian/src/widgets/model_settings_dialog.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/cli_probe.dart';
import 'package:feijian/src/services/model_settings.dart';
import 'package:feijian/src/services/secret_store.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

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

/// 等切换动画放完（对话框里有定时器，不能用 pumpAndSettle 等到底）。
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// 保存要真的写设置文件：真实等待和 pump 交替，直到对话框关掉。
Future<void> saved(WidgetTester tester) async {
  for (var i = 0; i < 100 && find.text('取消').evaluate().isNotEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await settle(tester);
}

void main() {
  late Directory tmp;
  late _FakeProbe probe;
  late ModelSettings models;
  final real = CliProbe.instance;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('model_setup_test');
    final settings = AppSettings(File(p.join(tmp.path, 'settings.json')));
    models = ModelSettings(settings: settings, secrets: MemorySecretStore());
    probe = CliProbe.instance = _FakeProbe();
    // 从“用我的订阅”那一栏开始。（无界面测试的字体比真实字体高，“用 API key”那一栏会报溢出；
    // 新电脑默认停在哪一栏由 integration_test/model_setup_e2e_test.dart 检查。）
    await models.save(const ModelConfig(provider: ModelProvider.codex));
  });

  tearDown(() async {
    CliProbe.instance = real;
    await tmp.delete(recursive: true);
  });

  Future<Future<ModelConfig?>> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 1200);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    final result = showModelSettingsDialog(tester.element(find.byType(Scaffold)), models);
    await settle(tester);
    return result;
  }

  /// 对话框每 4 秒自己重新看一眼。
  Future<void> recheck(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
  }

  testWidgets('新电脑想用订阅：没装 → 装好没登录 → 登录好，一步步带着走', (tester) async {
    final result = await open(tester);
    expect(find.text('还没安装'), findsNWidgets(3));
    expect(find.text('第 1 步 · 安装 Codex'), findsOneWidget);

    // 没装就点保存：不关、不报错，把这一步标出来。
    await tester.tap(find.text('保存'));
    await settle(tester);
    expect(find.text('先安装 Codex'), findsOneWidget);
    await tester.tap(find.text('安装说明'));
    await tester.pump();
    expect(probe.opened, ['安装 codex']);

    // 装好（没登录）→ 自己进到第 2 步。
    probe.paths[CliAgentKind.codex] = '/opt/homebrew/bin/codex';
    probe.logins[CliAgentKind.codex] = CliLogin.loggedOut;
    await recheck(tester);
    expect(find.text('还没登录'), findsOneWidget);
    expect(find.text('第 2 步 · 登录你的 ChatGPT 账号'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await settle(tester);
    expect(find.text('先登录你的 ChatGPT 账号'), findsOneWidget, reason: '没登录也不让保存');
    await tester.tap(find.text('去登录'));
    await settle(tester);
    expect(probe.opened.last, '登录 codex');
    expect(find.text('重新打开'), findsOneWidget);
    expect(find.textContaining('等你在浏览器里登录'), findsOneWidget);

    // 登录好 → 自己打勾，可以保存。
    probe.logins[CliAgentKind.codex] = CliLogin.loggedIn;
    await recheck(tester);
    expect(find.text('✓ 可以用'), findsOneWidget);
    expect(find.text('重新打开'), findsNothing);
    await tester.tap(find.text('保存'));
    await saved(tester);
    expect((await result)!.provider, ModelProvider.codex);
    expect(models.load()!.provider, ModelProvider.codex);
  });

  testWidgets('已经装好登录好的：不出现步骤，直接能保存', (tester) async {
    await tester.runAsync(() => models.save(const ModelConfig(provider: ModelProvider.claude)));
    probe.paths[CliAgentKind.claude] = '/Users/x/.local/bin/claude';
    probe.logins[CliAgentKind.claude] = CliLogin.loggedIn;
    final result = await open(tester);
    expect(find.text('✓ 可以用'), findsOneWidget);
    expect(find.textContaining('第 1 步'), findsNothing);
    expect(find.textContaining('第 2 步'), findsNothing);
    await tester.tap(find.text('保存'));
    await saved(tester);
    expect((await result)!.provider, ModelProvider.claude);
  });

  testWidgets('Gemini 查不了登录状态：装了就能选，提醒先测试', (tester) async {
    await tester.runAsync(() => models.save(const ModelConfig(provider: ModelProvider.gemini)));
    probe.paths[CliAgentKind.gemini] = '/opt/homebrew/bin/gemini';
    await open(tester);
    expect(find.text('✓ 已安装'), findsOneWidget);
    expect(find.textContaining('第一次用先点“测试连接”'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await settle(tester);
  });

  test('报错里说了要重新登录才给“去重新登录”', () {
    final billing = CliAgentClient.cliProblem(CliAgentKind.claude, 'a payment is past due')!.message;
    final login = CliAgentClient.cliProblem(CliAgentKind.codex, 'Not logged in')!.message;
    final quota = CliAgentClient.cliProblem(CliAgentKind.codex, 'usage limit reached')!.message;
    expect(aiErrorNeedsLogin(billing), isTrue);
    expect(aiErrorNeedsLogin(login), isTrue);
    expect(aiErrorNeedsLogin(quota), isFalse);
    expect(aiErrorNeedsLogin('提取声音失败：xxx'), isFalse);
  });
}

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:feijian_online/feijian_online.dart' show CliProcesses;
import 'package:material_ui/material_ui.dart';

import 'services/app_updater.dart';
import 'services/engine_service.dart';
import 'shell/app_shell.dart';
import 'shell/welcome_screen.dart';
import 'theme.dart';
import 'widgets/ui_scale.dart';

class FeijianApp extends StatefulWidget {
  const FeijianApp({super.key, required this.engine, this.showWelcome = true});

  final EngineService engine;

  /// 与 4.0 一样，每次启动先显示欢迎页。测试里可以跳过。
  final bool showWelcome;

  @override
  State<FeijianApp> createState() => _FeijianAppState();
}

class _FeijianAppState extends State<FeijianApp> {
  late bool _welcome = widget.showWelcome;

  /// 退出非剪时结束它启动的 Codex / Claude Code / Gemini（出方案、出图），免得在后台继续用掉订阅额度。
  late final _lifecycle = AppLifecycleListener(
    onExitRequested: () async {
      await CliProcesses.killAll();
      // 有下好的新版：退出以后换上。
      await AppUpdater.instance?.applyOnExit();
      return AppExitResponse.exit;
    },
  );

  @override
  void initState() {
    super.initState();
    _lifecycle;
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(CliProcesses.killAll());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '非丨剪',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      // 包在 Navigator 外面：页面、对话框、抽屉一起按 kUiScale 缩放。
      builder: (context, child) => UiScale(scale: kUiScale, child: child!),
      home: AnimatedSwitcher(
        duration: const Duration(milliseconds: 200),
        child: _welcome
            ? WelcomeScreen(key: const ValueKey('welcome'), onStart: () => setState(() => _welcome = false))
            : AppShell(key: const ValueKey('shell'), engine: widget.engine),
      ),
    );
  }
}

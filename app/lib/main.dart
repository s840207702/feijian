import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'src/agent/agent_main.dart';
import 'src/app.dart';
import 'src/services/app_update.dart';
import 'src/services/app_updater.dart';
import 'src/services/desktop_paths.dart';
import 'src/services/desktop_window.dart';
import 'src/services/engine_service.dart';
import 'src/shell/update_ui.dart';

Future<void> main(List<String> args) async {
  if (isAgentLaunch(args)) return runAgent(args);
  WidgetsFlutterBinding.ensureInitialized();
  // macOS 版走 Developer ID + DMG 分发，已关闭 App Sandbox，跳过 file_picker 的沙盒权限检查。
  if (Platform.isMacOS) await FilePicker.skipEntitlementsChecks();
  await DesktopWindow.setUp();
  await DesktopPaths.init();
  final engine = await EngineService.create();
  // 检查更新：只在构建时带了版本号时做（调试运行、测试里不联网）。在后台查，不等它。
  if (kAppVersionKnown) {
    final update = AppUpdate.instance = AppUpdate(currentVersion: kAppVersion);
    final updater = AppUpdater.instance = AppUpdater(update, target: InstallTarget.find());
    void hint() => DesktopWindow.showUpdateHint(updateHint(updater));
    update.addListener(hint);
    updater.addListener(hint);
    unawaited(update.checkOnLaunch());
    unawaited(updater.restore());
  }
  runApp(FeijianApp(engine: engine));
}

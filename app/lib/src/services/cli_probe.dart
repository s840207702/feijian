import 'package:feijian_online/feijian_online.dart';
import 'package:url_launcher/url_launcher.dart';

/// 本机命令行助手（Codex / Claude Code / Gemini）装了没有、登录了没有，以及带用户去装、去登录。
/// 包一层是为了测试和截图时能换成假的（模拟一台什么都没装的新电脑）。
class CliProbe {
  static CliProbe instance = CliProbe();

  /// 找到返回命令的位置，没装返回 null。
  Future<String?> locate(CliAgentKind kind) => CliAgentClient.locate(kind);

  Future<CliLogin> loginState(CliAgentKind kind, String executable) => CliSetup.loginState(kind, executable);

  /// 打开安装说明（浏览器）。
  Future<bool> openInstallGuide(CliAgentKind kind) =>
      launchUrl(Uri.parse(CliSetup.installUrl(kind)), mode: LaunchMode.externalApplication);

  /// 打开终端运行登录命令。
  Future<bool> openLogin(CliAgentKind kind, String executable) => CliSetup.openLoginTerminal(kind, executable);
}

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'llm_client.dart';

/// 本机命令行助手的登录状态。
enum CliLogin {
  loggedIn,
  loggedOut,

  /// 这个助手没有“查登录状态”的命令（Gemini），或者没查出来：要真调用一次才知道。
  unknown,
}

/// 帮新用户把“用我的订阅”接通：装了没有（[CliAgentClient.locate]）、登录了没有、怎么登录。
///
/// 非剪不替用户安装命令行助手（各家装法不同，有的要先装 Node），只带到官方的安装说明；
/// 登录是打开一个终端窗口运行助手自己的登录命令，用户在弹出的浏览器里点同意，非剪不经手账号和密码。
abstract final class CliSetup {
  /// 官方的安装说明。以后换成工具箱网站的专题页时只改这里。
  static String installUrl(CliAgentKind kind) => switch (kind) {
    CliAgentKind.codex => 'https://github.com/openai/codex#quickstart',
    CliAgentKind.claude => 'https://claude.com/claude-code',
    CliAgentKind.gemini => 'https://github.com/google-gemini/gemini-cli#quickstart',
  };

  /// 用户买的是哪家的订阅（引导文案里用）。
  static String accountName(CliAgentKind kind) => switch (kind) {
    CliAgentKind.codex => 'ChatGPT',
    CliAgentKind.claude => 'Claude',
    CliAgentKind.gemini => 'Google',
  };

  /// 查登录状态的命令；没有这种命令的返回 null。
  static List<String>? statusArgs(CliAgentKind kind) => switch (kind) {
    CliAgentKind.codex => const ['login', 'status'],
    CliAgentKind.claude => const ['auth', 'status'],
    CliAgentKind.gemini => null,
  };

  /// 登录命令的参数。Gemini 没有单独的登录命令：直接打开它，第一次会让用户登录。
  static List<String> loginArgs(CliAgentKind kind) => switch (kind) {
    CliAgentKind.codex => const ['login'],
    CliAgentKind.claude => const ['auth', 'login'],
    CliAgentKind.gemini => const [],
  };

  /// 从“查登录状态”命令的输出判断。
  static CliLogin parseStatus(CliAgentKind kind, int exitCode, String output) {
    final text = output.toLowerCase();
    switch (kind) {
      case CliAgentKind.claude:
        // `claude auth status` 输出 JSON：{"loggedIn": true, ...}
        final m = RegExp(r'"loggedin"\s*:\s*(true|false)').firstMatch(text);
        if (m != null) return m[1] == 'true' ? CliLogin.loggedIn : CliLogin.loggedOut;
        if (text.contains('not logged in')) return CliLogin.loggedOut;
        return CliLogin.unknown;
      case CliAgentKind.codex:
        // `codex login status`：已登录是 “Logged in using ChatGPT”（退出码 0），没登录是 “Not logged in”。
        if (text.contains('not logged in')) return CliLogin.loggedOut;
        if (text.contains('logged in')) return CliLogin.loggedIn;
        return exitCode == 0 ? CliLogin.unknown : CliLogin.loggedOut;
      case CliAgentKind.gemini:
        return CliLogin.unknown;
    }
  }

  /// 查 [executable] 登录了没有。不联网、不花额度；查不出来返回 [CliLogin.unknown]。
  static Future<CliLogin> loginState(CliAgentKind kind, String executable) async {
    final args = statusArgs(kind);
    if (args == null) return CliLogin.unknown;
    try {
      final r = await Process.run(
        executable,
        args,
        environment: CliAgentClient.cliEnvironment(),
        runInShell: CliProcesses.needsShell(executable),
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 15));
      return parseStatus(kind, r.exitCode, '${r.stdout}\n${r.stderr}');
    } catch (_) {
      return CliLogin.unknown;
    }
  }

  /// 终端里要运行的那一行（给用户看、也写进脚本）。
  static String loginCommandLine(CliAgentKind kind, String executable, {bool windows = false}) {
    final exe = windows ? "& '${executable.replaceAll("'", "''")}'" : "'${executable.replaceAll("'", r"'\''")}'";
    return [exe, ...loginArgs(kind)].join(' ');
  }

  /// macOS 上双击就在“终端”里运行的脚本内容。
  static String macLoginScript(CliAgentKind kind, String executable) {
    final path = CliAgentClient.cliEnvironment()['PATH'] ?? '';
    return [
      '#!/bin/zsh',
      '# 非剪：登录 ${kind.label}。登录完成后可以关掉这个窗口。',
      "export PATH='${path.replaceAll("'", r"'\''")}'",
      'cd ~',
      'clear',
      'echo "非剪：正在打开 ${kind.label} 的登录，请按提示在浏览器里登录 ${accountName(kind)} 账号。"',
      'echo "登录完成后回到非剪就行，这个窗口可以关掉。"',
      'echo',
      loginCommandLine(kind, executable),
      '',
    ].join('\n');
  }

  /// 打开一个终端窗口运行登录命令。打开了返回 true。
  static Future<bool> openLoginTerminal(CliAgentKind kind, String executable) async {
    try {
      if (Platform.isMacOS) {
        final dir = await Directory.systemTemp.createTemp('feijian_login_');
        final script = File(p.join(dir.path, '登录 ${kind.label}.command'));
        await script.writeAsString(macLoginScript(kind, executable));
        await Process.run('chmod', ['+x', script.path]);
        final r = await Process.run('open', [script.path]);
        return r.exitCode == 0;
      }
      if (Platform.isWindows) {
        await Process.start('cmd', [
          '/c',
          'start',
          'powershell',
          '-NoExit',
          '-Command',
          loginCommandLine(kind, executable, windows: true),
        ], mode: ProcessStartMode.detached);
        return true;
      }
    } catch (_) {}
    return false;
  }
}

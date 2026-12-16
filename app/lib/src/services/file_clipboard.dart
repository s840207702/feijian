import 'dart:io';

/// 把文件本身放到剪贴板（可以直接粘贴到微信、访达、资源管理器），4.0 加壳完成后会这样做。
///
/// 4.0 只在 Windows 上用 PowerShell `Set-Clipboard -Path`；5.0 在 macOS 上用 AppleScript 的 `POSIX file` 做同样的事。
abstract final class FileClipboard {
  /// 测试里设为 false，避免改动开发机剪贴板。
  static bool enabled = true;

  static Future<bool> copyFile(String path) async {
    if (!enabled || !File(path).existsSync()) return false;
    try {
      if (Platform.isMacOS) {
        // 路径作为参数传进脚本，不拼进脚本文本，任何字符都不用转义。
        final r = await Process.run('osascript', [
          '-e',
          'on run argv',
          '-e',
          'set the clipboard to (POSIX file (item 1 of argv))',
          '-e',
          'end run',
          path,
        ]);
        return r.exitCode == 0;
      }
      if (Platform.isWindows) {
        // 路径通过环境变量传进去，不拼进命令文本（文件名里的引号、弯引号不会改变命令的意思）；
        // -LiteralPath：文件名里的 [ ] 不当通配符（`成片 [1].gif` 用 -Path 会找不到或复制错文件）；
        // 出错时让 PowerShell 以非 0 退出，界面能如实提示“没复制上”。
        final r = await Process.run(
          'powershell',
          [
            '-NoProfile',
            '-Command',
            "\$ErrorActionPreference = 'Stop'; Set-Clipboard -LiteralPath \$env:FEIJIAN_CLIPBOARD_PATH",
          ],
          environment: {'FEIJIAN_CLIPBOARD_PATH': path},
        );
        return r.exitCode == 0;
      }
    } on ProcessException {
      return false;
    }
    return false;
  }
}

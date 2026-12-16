import 'dart:io';

/// 试听一小段 WAV：用系统自带的命令播放（不加播放器插件），结束进程就停。
class AudioPreview {
  AudioPreview._();

  /// 开始播放，返回播放进程（播完自己退出，kill 就停）。
  static Future<Process> start(String wav) {
    if (Platform.isMacOS) return Process.start('afplay', [wav]);
    if (Platform.isWindows) {
      final path = wav.replaceAll("'", "''");
      return Process.start('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "(New-Object System.Media.SoundPlayer '$path').PlaySync()",
      ]);
    }
    throw UnsupportedError('这个系统还不能试听');
  }
}

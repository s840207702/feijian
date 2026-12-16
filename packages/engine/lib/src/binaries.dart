import 'dart:io';

import 'package:path/path.dart' as p;

/// ffmpeg / ffprobe 可执行文件的位置。
class FfmpegBinaries {
  const FfmpegBinaries({required this.ffmpeg, required this.ffprobe, required this.source});

  final String ffmpeg;
  final String ffprobe;

  /// 来源说明，界面上展示。
  final String source;

  /// 查找顺序：
  ///
  /// 1. 环境变量 `FEIJIAN_FFMPEG_DIR`（开发调试用）；
  /// 2. 程序所在目录：Windows 是 `feijian.exe` 旁边，macOS 是 `Feijian.app/Contents/MacOS`。
  ///    打包脚本会把 ffmpeg 放到这里；
  /// 3. 系统 PATH。注意 macOS 从访达启动的程序拿不到终端里的 PATH，所以正式包必须内置。
  static FfmpegBinaries locate({
    Map<String, String>? environment,
    String? executablePath,
    bool Function(String path)? fileExists,
  }) {
    final env = environment ?? Platform.environment;
    final exists = fileExists ?? (path) => File(path).existsSync();
    final suffix = Platform.isWindows ? '.exe' : '';

    FfmpegBinaries? inDir(String dir, String source) {
      final ffmpeg = p.join(dir, 'ffmpeg$suffix');
      final ffprobe = p.join(dir, 'ffprobe$suffix');
      if (exists(ffmpeg) && exists(ffprobe)) {
        return FfmpegBinaries(ffmpeg: ffmpeg, ffprobe: ffprobe, source: source);
      }
      return null;
    }

    final override = env['FEIJIAN_FFMPEG_DIR'];
    if (override != null && override.isNotEmpty) {
      final found = inDir(override, '环境变量 FEIJIAN_FFMPEG_DIR');
      if (found != null) return found;
    }

    final exeDir = p.dirname(executablePath ?? Platform.resolvedExecutable);
    final bundled = inDir(exeDir, '内置');
    if (bundled != null) return bundled;

    return const FfmpegBinaries(ffmpeg: 'ffmpeg', ffprobe: 'ffprobe', source: '系统 PATH');
  }
}

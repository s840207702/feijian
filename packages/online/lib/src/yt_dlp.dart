import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// yt-dlp 下载结果。
class YtDlpResult {
  const YtDlpResult({required this.ok, this.filePath, this.title, this.error});

  final bool ok;
  final String? filePath;
  final String? title;
  final String? error;
}

/// yt-dlp 接口，测试里可以替换。
abstract interface class YtDlp {
  /// [onProgress] 报下载进度：[fraction] 0~1（不知道总大小时为 null），[bytes] 已经下了多少字节。
  Future<YtDlpResult> download(String url, String outputDir, {void Function(double? fraction, int? bytes)? onProgress});
}

/// 调用 yt-dlp 可执行文件。参数与 4.0 的 `ydl_opts` 对应：
/// `bv*+ba/b/best`、文件名用标题、不下载播放列表、重试 2 次、超时 15 秒；合并音视频用随包的 ffmpeg。
class ProcessYtDlp implements YtDlp {
  ProcessYtDlp(this.executable, {this.ffmpegPath, this.onStart});

  final String executable;
  final String? ffmpegPath;

  /// 下载程序启动后叫一次（软件用它让下载跟着自己一起结束）。
  final void Function(Process process)? onStart;

  /// 查找顺序：环境变量 `FEIJIAN_YTDLP` → 程序目录（随包分发）→ 系统 PATH。找不到返回 null。
  static Future<ProcessYtDlp?> locate({
    String? ffmpegPath,
    Map<String, String>? environment,
    String? executablePath,
    void Function(Process process)? onStart,
  }) async {
    final env = environment ?? Platform.environment;
    final name = Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp';
    final candidates = [
      if ((env['FEIJIAN_YTDLP'] ?? '').isNotEmpty) env['FEIJIAN_YTDLP']!,
      p.join(p.dirname(executablePath ?? Platform.resolvedExecutable), name),
      name,
    ];
    for (final c in candidates) {
      if (c != name && !File(c).existsSync()) continue;
      try {
        final r = await Process.run(c, ['--version']);
        if (r.exitCode == 0) return ProcessYtDlp(c, ffmpegPath: ffmpegPath, onStart: onStart);
      } on ProcessException {
        continue;
      }
    }
    return null;
  }

  @override
  Future<YtDlpResult> download(
    String url,
    String outputDir, {
    void Function(double? fraction, int? bytes)? onProgress,
  }) async {
    final before = _mediaFiles(outputDir);
    final progress = YtDlpProgress(onProgress);
    try {
      final result = await _runWithTimeout(
        executable,
        [
          '-f',
          'bv*+ba/b/best',
          '-o',
          p.join(outputDir, '%(title)s.%(ext)s'),
          '--no-playlist',
          '--retries',
          '2',
          '--fragment-retries',
          '2',
          '--socket-timeout',
          '15',
          // --print 会让 yt-dlp 安静下来；--progress 照样报进度，按下面的格式一行一条，读出来给顶部进度条。
          '--progress',
          '--newline',
          '--progress-template',
          'download:${YtDlpProgress.marker}%(progress.downloaded_bytes)s/%(progress.total_bytes)s/%(progress.total_bytes_estimate)s',
          '--no-simulate',
          '--print',
          'title',
          '--print',
          'after_move:filepath',
          if (ffmpegPath != null) ...['--ffmpeg-location', ffmpegPath!],
          url,
        ],
        stdoutEncoding: const Utf8Codec(allowMalformed: true),
        stderrEncoding: const Utf8Codec(allowMalformed: true),
        onLine: progress.take,
      );
      if (result.exitCode != 0) {
        final err = (result.stderr as String).trim().split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? '';
        return YtDlpResult(ok: false, error: 'yt-dlp失败: $err');
      }
      final lines = (result.stdout as String).split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
      final title = lines.isNotEmpty ? lines.first : null;
      var file = lines.length > 1 ? lines.last : null;
      if (file == null || !File(file).existsSync()) {
        // 与 4.0 相同：找下载前后新增的媒体文件，按修改时间取最新。
        final added = _mediaFiles(outputDir).difference(before).toList()
          ..sort((a, b) => File(b).lastModifiedSync().compareTo(File(a).lastModifiedSync()));
        file = added.firstOrNull;
      }
      if (file == null) return const YtDlpResult(ok: false, error: 'yt-dlp失败: yt-dlp 下载后未检测到媒体文件');
      return YtDlpResult(ok: true, filePath: file, title: title ?? 'unknown_video');
    } on ProcessException catch (e) {
      return YtDlpResult(ok: false, error: 'yt-dlp失败: ${e.message}');
    }
  }

  /// 一次下载最长等多久（直播、卡住的后处理不会让界面一直停在“下载中”）。
  static const downloadTimeout = Duration(minutes: 30);

  /// 边跑边一行一行读输出：[onLine] 认出是进度的行返回 true，不放进结果里。
  Future<ProcessResult> _runWithTimeout(
    String exe,
    List<String> args, {
    required Encoding stdoutEncoding,
    required Encoding stderrEncoding,
    bool Function(String line)? onLine,
  }) async {
    final process = await Process.start(exe, args);
    onStart?.call(process);
    Future<String> collect(Stream<List<int>> stream, Encoding encoding) async {
      final buf = StringBuffer();
      await for (final line in stream.transform(encoding.decoder).transform(const LineSplitter())) {
        if (onLine?.call(line) ?? false) continue;
        buf.writeln(line);
      }
      return buf.toString();
    }

    final out = collect(process.stdout, stdoutEncoding);
    final err = collect(process.stderr, stderrEncoding);
    final code = await process.exitCode.timeout(
      downloadTimeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    final stderr = code == -1 ? '下载超时（${downloadTimeout.inMinutes} 分钟）' : await err;
    return ProcessResult(process.pid, code, code == -1 ? '' : await out, stderr);
  }

  static Set<String> _mediaFiles(String dir) {
    const exts = {
      '.mp4',
      '.flv',
      '.webm',
      '.mkv',
      '.avi',
      '.mov',
      '.m4v',
      '.3gp',
      '.mp3',
      '.m4a',
      '.aac',
      '.wav',
      '.ogg',
    };
    final d = Directory(dir);
    if (!d.existsSync()) return {};
    return d
        .listSync()
        .whereType<File>()
        .map((f) => f.path)
        .where((x) => exts.contains(p.extension(x).toLowerCase()))
        .toSet();
  }
}

/// 读 yt-dlp 的进度行（`[fj-progress]已下字节/总字节/估计总字节`，不知道的是 `NA`）。
///
/// 视频和声音分开下（`bv*+ba`）时会先后下两个文件：第一个算前九成，后面的算最后一成，进度不往回跳。
class YtDlpProgress {
  YtDlpProgress(this.onProgress);

  static const marker = '[fj-progress]';

  final void Function(double? fraction, int? bytes)? onProgress;
  int _part = 0, _last = 0, _doneBytes = 0;

  /// 是进度行就处理并返回 true。
  bool take(String line) {
    final at = line.indexOf(marker);
    if (at < 0) return false;
    final parts = line.substring(at + marker.length).trim().split('/');
    final got = int.tryParse(parts.first.split('.').first);
    if (got == null) return true;
    int? number(int i) => i < parts.length ? int.tryParse(parts[i].split('.').first) : null;
    final total = number(1) ?? number(2);
    // 已下的字节变少了：开始下下一个文件。
    if (got < _last) {
      _doneBytes += _last;
      _part++;
    }
    _last = got;
    final f = total == null || total <= 0 ? null : (got / total).clamp(0.0, 1.0);
    final overall = f == null ? null : (_part == 0 ? f * 0.9 : 0.9 + f * 0.1);
    onProgress?.call(overall, _doneBytes + got);
    return true;
  }
}

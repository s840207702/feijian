import '../media_formats.dart';

/// 字幕：本地音视频转写、在线链接提取文案。文件格式和命名沿用 4.0 的 `subtitle_tab.py`。

/// 一句字幕，单位秒。
class SubtitleLine {
  const SubtitleLine(this.start, this.end, this.text);

  final double start;
  final double end;
  final String text;

  @override
  bool operator ==(Object other) =>
      other is SubtitleLine && other.start == start && other.end == end && other.text == text;

  @override
  int get hashCode => Object.hash(start, end, text);

  @override
  String toString() => 'SubtitleLine($start–$end $text)';
}

/// 本地拖入支持的格式：4.0 只认 `mp4 avi mov mkv` 和 `mp3 wav aac m4a flac`，
/// 5.0 认觅音能处理的所有音视频（本页下载的 WebM、Ogg 也能直接拖回来识别）。
bool isSubtitleSource(String path) => isVideoFile(path) || isAudioFile(path);

/// 格式不支持时的提示。
const String subtitleFormatHint =
    '仅支持常见的音视频格式:\n视频: mp4, mov, mkv, avi, webm, flv 等\n音频: mp3, wav, m4a, aac, flac, ogg 等';

/// 本地语音识别用的音频：16kHz 单声道 16 位 PCM 原始数据（不带文件头）。
///
/// 只取第一条音轨（多音轨时 FFmpeg 会挑声道最多的一条，可能是静音轨）；按原片的时间轴对齐，
/// 音轨晚开始时在前面补静音（不然识别出的时间从音轨开头算，导回原片后整份字幕提前）。
List<String> asrAudioArgs(String input, String output) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  input,
  '-map',
  '0:a:0',
  '-af',
  'aresample=async=1:first_pts=0',
  '-vn',
  '-ar',
  '16000',
  '-ac',
  '1',
  '-f',
  's16le',
  '-c:a',
  'pcm_s16le',
  output,
];

/// SRT 时间戳 `HH:MM:SS,mmm`。
String srtTimestamp(double seconds) {
  final ms = (seconds * 1000).round().clamp(0, 1 << 52);
  final h = ms ~/ 3600000;
  final m = (ms % 3600000) ~/ 60000;
  final s = (ms % 60000) ~/ 1000;
  final milli = ms % 1000;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(h)}:${two(m)}:${two(s)},${milli.toString().padLeft(3, '0')}';
}

/// SRT 内容：序号、时间、文字、空行（4.0 的 `generate_srt`）。
String buildSrt(List<SubtitleLine> lines) {
  final buffer = StringBuffer();
  for (final (i, line) in lines.indexed) {
    buffer
      ..writeln(i + 1)
      ..writeln('${srtTimestamp(line.start)} --> ${srtTimestamp(line.end)}')
      ..writeln(line.text)
      ..writeln();
  }
  return buffer.toString();
}

/// TXT 内容：每句一行（4.0 同时生成的 txt）。
String buildTxt(List<SubtitleLine> lines) => lines.map((l) => l.text).join('\n');

/// 每次导出一个新目录：`非丨已提取_20261129_183005`（与 4.0 相同）。
String subtitleExportFolderName(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '非丨已提取_${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 在线提取时用视频标题当文件名（4.0 的 `_sanitize_filename`）：非法字符换成下划线，最多 100 字。
/// 5.0 还去掉控制字符、末尾的点和空格，避开 Windows 的保留名（CON、NUL、COM1 等存不了）。
String subtitleTitleFileName(String? title) {
  var cleaned = (title ?? '').trim().replaceAll(RegExp(r'[\x00-\x1f]'), '');
  for (final ch in r'\/:*?"<>|#'.split('')) {
    cleaned = cleaned.replaceAll(ch, '_');
  }
  if (cleaned.length > 100) cleaned = cleaned.substring(0, 100);
  cleaned = cleaned.replaceFirst(RegExp(r'[. ]+$'), '');
  if (cleaned.isEmpty) return 'video';
  if (RegExp(r'^(con|prn|aux|nul|com\d|lpt\d)$', caseSensitive: false).hasMatch(cleaned)) cleaned = '${cleaned}_';
  return cleaned;
}

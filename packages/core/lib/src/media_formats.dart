import 'package:path/path.dart' as p;

/// 旧版 `miyin_tab.is_supported_video_format` 的视频扩展名，5.0 补上相机常用的 `.mts`、`.m2ts`。
const Set<String> videoExtensions = {
  '.mp4', '.mov', '.avi', '.3gp', '.mkv', '.flv', '.wmv', '.mpeg', //
  '.mpg', '.webm', '.h264', '.rm', '.rmvb', '.vob', '.ts', '.m4v', '.mts', '.m2ts',
};

/// 旧版 `SUPPORTED_AUDIO_FORMATS` 的音频扩展名（大小写不敏感），5.0 补上 `.aif`、`.caf`（苹果录音）、`.m4b`（有声书）、`.oga`。
const Set<String> audioExtensions = {
  '.mp3', '.wav', '.flac', '.m4a', '.aac', '.ogg', '.wma', '.aiff', //
  '.alac', '.ac3', '.amr', '.ape', '.au', '.mka', '.opus', '.ra', '.wv',
  '.aif', '.caf', '.m4b', '.oga',
};

/// 小写扩展名，带点，例如 `.mp4`。
String lowerExtension(String path) => p.extension(path).toLowerCase();

bool isVideoFile(String path) => videoExtensions.contains(lowerExtension(path));

bool isAudioFile(String path) => audioExtensions.contains(lowerExtension(path));

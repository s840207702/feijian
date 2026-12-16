import 'dart:convert';

import 'package:path/path.dart' as p;

import '../media_formats.dart';

/// 觅音（5.26.0 重做成“声音”模块）：拖进视频或音频，再选做什么。
/// 提取音频沿用 `miyin.dart` 的规则，这里是音量统一、降噪、人声分离和它们共用的命名、输出格式。

/// 声音能做的事。
enum SoundAction {
  extract('提取音频', '视频的声音存成 WAV', '剪辑、配音用'),
  loudness('音量统一', '忽大忽小调成一样响', '多条素材、合集'),
  denoise('降噪', '去掉底噪、电流声', '口播、录屏、网课'),
  separate('人声分离', '人声、配乐各存一份', '去背景音乐、要伴奏');

  const SoundAction(this.label, this.description, this.usage);
  final String label;
  final String description;
  final String usage;
}

/// 能处理的文件：视频或音频。
bool isSoundFile(String path) => isVideoFile(path) || isAudioFile(path);

/// 成品文件名里加的后缀：`采访_降噪.mp4`。
String soundSuffix(SoundAction action) => switch (action) {
  SoundAction.extract => '',
  SoundAction.loudness => '_音量统一',
  SoundAction.denoise => '_降噪',
  SoundAction.separate => '',
};

/// 处理完存成什么格式。
class SoundOutput {
  const SoundOutput(this.extension, this.audioArgs, {this.video = false});

  /// 带点的扩展名。
  final String extension;

  /// 音频的编码参数。
  final List<String> audioArgs;

  /// 成品是视频（画面原样搬过去，只换声音）。
  final bool video;
}

/// 降噪、音量统一处理完存成什么：视频还是视频（画面不重新压，只换声音），音频尽量还是原来的格式。
///
/// 视频：MP4 / MOV / M4V / MKV 保持原容器，其余的（AVI、WMV、FLV 等放不了 AAC 或者放了很多播放器不认）改存 MKV。
/// 音频：无损的（WAV、FLAC、AIFF）还是无损，[bits] 超过 16 位的保留 24 位；MP3、M4A、AAC、OGG、OPUS 还是原格式；
/// 其余少见的格式存 WAV。
SoundOutput soundOutputFor(String input, {int? bits}) {
  final ext = lowerExtension(input);
  if (isVideoFile(input)) {
    const aac = ['-c:a', 'aac', '-b:a', '256k'];
    return switch (ext) {
      '.mp4' || '.m4v' || '.mov' => SoundOutput(ext, const [...aac, '-movflags', '+faststart'], video: true),
      _ => const SoundOutput('.mkv', aac, video: true),
    };
  }
  final hiRes = (bits ?? 16) > 16;
  return switch (ext) {
    '.flac' => SoundOutput('.flac', ['-c:a', 'flac', '-sample_fmt', hiRes ? 's32' : 's16']),
    '.mp3' => const SoundOutput('.mp3', ['-c:a', 'libmp3lame', '-b:a', '320k']),
    '.m4a' || '.aac' || '.m4b' => const SoundOutput('.m4a', ['-c:a', 'aac', '-b:a', '256k', '-movflags', '+faststart']),
    '.ogg' || '.oga' => const SoundOutput('.ogg', ['-c:a', 'libvorbis', '-b:a', '320k']),
    '.opus' => const SoundOutput('.opus', ['-c:a', 'libopus', '-b:a', '128k']),
    _ => SoundOutput('.wav', ['-c:a', hiRes ? 'pcm_s24le' : 'pcm_s16le', '-rf64', 'auto']),
  };
}

/// 成品路径：`文件夹/名字_降噪.mp4`；重名或者会盖掉原文件时加 `_1`、`_2`。
String soundOutputPath(
  String input,
  String folder, {
  required SoundAction action,
  required String extension,
  required bool Function(String) taken,
}) {
  final base = '${p.basenameWithoutExtension(input)}${soundSuffix(action)}';
  var candidate = p.join(folder, '$base$extension');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i$extension');
  }
  return candidate;
}

// ---------------------------------------------------------------------------
// 音量统一
// ---------------------------------------------------------------------------

/// 统一到多响：-16 LUFS（短视频、播客常用的响度；各平台自己还会再调，-16 两边都不吃亏），峰值不超过 -1.5 dB。
const double loudnessTarget = -16;
const double loudnessPeak = -1.5;

/// 一个文件量出来的响度。
class LoudnessStats {
  const LoudnessStats({
    required this.integrated,
    required this.truePeak,
    required this.range,
    required this.threshold,
    required this.offset,
  });

  /// 整体响度（LUFS）。完全没声音时是负无穷。
  final double integrated;
  final double truePeak;
  final double range;
  final double threshold;
  final double offset;

  /// 没有声音（全是静音），没法调。
  bool get silent => !integrated.isFinite || integrated < -69;

  /// 和目标差不到半个单位，不用调。
  bool get alreadyThere => (integrated - loudnessTarget).abs() < 0.5 && truePeak <= loudnessPeak + 0.1;
}

/// 第一遍：只量不改。结果在 FFmpeg 的日志末尾，用 [parseLoudness] 读。
List<String> loudnessMeasureArgs(String input) => [
  '-hide_banner', '-nostats', '-i', input, '-vn', '-sn', '-dn', //
  '-af', 'loudnorm=I=$loudnessTarget:TP=$loudnessPeak:LRA=11:print_format=json',
  '-f', 'null', '-',
];

/// 从 [loudnessMeasureArgs] 的日志里读出响度；读不到返回 null。
LoudnessStats? parseLoudness(String log) {
  final start = log.lastIndexOf('{');
  final end = log.lastIndexOf('}');
  if (start < 0 || end < start) return null;
  final Object? json;
  try {
    json = jsonDecode(log.substring(start, end + 1));
  } on FormatException {
    return null;
  }
  if (json is! Map) return null;
  final Map<Object?, Object?> map = json;
  double? number(String key) {
    final v = '${map[key] ?? ''}';
    if (v == '-inf') return double.negativeInfinity;
    if (v == 'inf') return double.infinity;
    return double.tryParse(v);
  }

  final i = number('input_i'), tp = number('input_tp'), lra = number('input_lra');
  final thresh = number('input_thresh'), offset = number('target_offset');
  if (i == null || tp == null || lra == null || thresh == null || offset == null) return null;
  return LoudnessStats(integrated: i, truePeak: tp, range: lra, threshold: thresh, offset: offset);
}

/// 第二遍的滤镜：按量出来的数整体调音量（不压缩，强弱对比不变）。
///
/// 只有“目标的动态范围不小于原来的”时 FFmpeg 才整体调，否则会改成边播边压、声音发飘，所以把动态范围设成
/// 不小于量出来的值。整体调大后峰值会超的（很安静但偶尔有很响的一下），FFmpeg 自己会改用带限幅的方式。
String loudnessFilter(LoudnessStats s) {
  String f(double v) => v.toStringAsFixed(2);
  final lra = s.range.clamp(7.0, 50.0);
  return 'loudnorm=I=$loudnessTarget:TP=$loudnessPeak:LRA=${f(lra)}'
      ':measured_I=${f(s.integrated)}:measured_TP=${f(s.truePeak)}:measured_LRA=${f(s.range)}'
      ':measured_thresh=${f(s.threshold)}:offset=${f(s.offset)}:linear=true';
}

/// 第二遍：调好音量存成 [output]。视频的画面原样搬过去；[sampleRate] 是原来的采样率（滤镜内部会升到 192kHz，要转回来）。
List<String> loudnessApplyArgs({
  required String input,
  required String output,
  required LoudnessStats stats,
  required SoundOutput format,
  int? sampleRate,
}) => [
  '-y', '-i', input, //
  if (format.video) ...['-map', '0:v:0', '-map', '0:a:0', '-c:v', 'copy'] else '-vn',
  '-sn', '-dn',
  '-af', loudnessFilter(stats),
  '-ar', '${_rate(sampleRate, format)}',
  ...format.audioArgs,
  output,
];

/// 成品的采样率：沿用原来的；OPUS 只有 48kHz，读不到时用 48kHz。
int _rate(int? sampleRate, SoundOutput format) {
  if (format.extension == '.opus') return 48000;
  if (sampleRate == null || sampleRate < 8000) return 48000;
  return sampleRate > 96000 ? 96000 : sampleRate;
}

// ---------------------------------------------------------------------------
// 降噪
// ---------------------------------------------------------------------------

/// 降噪模型吃的采样率。
const int denoiseSampleRate = 48000;

/// 降噪时处理几个声道：单声道就一个，其余都按双声道（5.1 之类先混成双声道）。
int denoiseChannels(int? sourceChannels) => (sourceChannels ?? 2) <= 1 ? 1 : 2;

/// 把声音解成模型能吃的原始数据（32 位浮点，声道交错）。
/// 声音按原片的时间对齐（音轨比画面晚开始的在开头补静音），处理完放回去和画面对得上。
List<String> denoiseDecodeArgs({required String input, required String output, required int channels}) => [
  '-y', '-i', input, '-vn', '-sn', '-dn', //
  '-af', 'aresample=async=1:first_pts=0',
  '-ac', '$channels', '-ar', '$denoiseSampleRate',
  '-f', 'f32le', '-c:a', 'pcm_f32le', output,
];

/// 把降噪后的原始数据 [pcm] 存成 [output]；视频的画面从 [source] 原样搬过来。
List<String> denoiseEncodeArgs({
  required String source,
  required String pcm,
  required String output,
  required int channels,
  required SoundOutput format,
}) => [
  '-y', //
  '-f', 'f32le', '-ar', '$denoiseSampleRate', '-ac', '$channels', '-i', pcm,
  if (format.video) ...['-i', source, '-map', '1:v:0', '-map', '0:a:0', '-c:v', 'copy'],
  '-sn', '-dn',
  ...format.audioArgs,
  output,
];

// ---------------------------------------------------------------------------
// 人声分离
// ---------------------------------------------------------------------------

/// 人声分离模型（UVR 的 MDX-Net）吃的格式：44.1kHz 双声道。
const int separateSampleRate = 44100;

/// 把声音解成模型能吃的原始数据（32 位浮点、双声道交错）；时间对齐方式同 [denoiseDecodeArgs]。
List<String> separateDecodeArgs({required String input, required String output}) => [
  '-y', '-i', input, '-vn', '-sn', '-dn', //
  '-af', 'aresample=async=1:first_pts=0',
  '-ac', '2', '-ar', '$separateSampleRate',
  '-f', 'f32le', '-c:a', 'pcm_f32le', output,
];

/// 把分出来的一条原始数据 [pcm] 存成 WAV（16 位）。
List<String> separateEncodeArgs({required String pcm, required String output}) => [
  '-y', //
  '-f', 'f32le', '-ar', '$separateSampleRate', '-ac', '2', '-i', pcm,
  '-c:a', 'pcm_s16le', '-rf64', 'auto', output,
];

/// 人声分离要留哪一份（5.33.0）：只要人声、只要配乐，或者两份都要。
enum SeparateKeep {
  vocals('只要人声', '去掉背景音乐'),
  music('只要配乐', '去掉说话声'),
  both('两份都要', '各存一个 WAV');

  const SeparateKeep(this.label, this.description);
  final String label;
  final String description;

  bool get vocalsKept => this != SeparateKeep.music;
  bool get musicKept => this != SeparateKeep.vocals;
}

/// 分出来的文件：`名字_人声.wav`、`名字_伴奏.wav`。有一个重名就两个一起加序号（`名字_1_人声.wav`），成对好认。
/// 只留一份时（[keep]）只看留下的那个重不重名。
({String vocals, String music}) separateOutputPaths(
  String input,
  String folder, {
  required bool Function(String) taken,
  SeparateKeep keep = SeparateKeep.both,
}) {
  final name = p.basenameWithoutExtension(input);
  for (var i = 0; ; i++) {
    final base = i == 0 ? name : '${name}_$i';
    final vocals = p.join(folder, '${base}_人声.wav'), music = p.join(folder, '${base}_伴奏.wav');
    final kept = [if (keep.vocalsKept) vocals, if (keep.musicKept) music];
    final clash = kept.any((c) => taken(c) || p.equals(c, input));
    if (!clash) return (vocals: vocals, music: music);
  }
}

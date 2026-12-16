import 'dart:math' as math;

import 'package:path/path.dart' as p;

/// 改画：视频改尺寸（加黑边适配目标比例）、转格式（含 GIF 严格小于 10MB）。
/// 参数与命名沿用 4.0 `gaihua_tab.py` 和 `gif_conversion.py`。

const Set<String> gaihuaVideoExtensions = {
  '.mp4', '.mov', '.avi', '.mkv', '.wmv', '.flv', '.webm', '.m4v', '.3gp', '.mpeg', '.mpg', '.ts', //
};

bool isGaihuaVideo(String path) => gaihuaVideoExtensions.contains(p.extension(path).toLowerCase());

/// 尺寸选择框里的一张卡片。
class SizeOption {
  const SizeOption(this.ratio, this.width, this.height, this.desc, this.usage);

  final String ratio;
  final int width;
  final int height;
  final String desc;
  final String usage;

  String get label => '${width}x$height';
}

const List<SizeOption> popularSizes = [
  SizeOption('16:9', 1920, 1080, '横版高清视频', 'B站、YouTube'),
  SizeOption('9:16', 1080, 1920, '竖版短视频', '抖音、快手'),
  SizeOption('1:1', 1080, 1080, '方形视频', '朋友圈、Ins'),
];

const List<SizeOption> proSizes = [
  SizeOption('4:3', 1440, 1080, '经典电视比例', '怀旧、老电影风格'),
  SizeOption('3:4', 1080, 1440, '竖版海报比例', '适合竖版封面设计'),
  SizeOption('21:9', 2560, 1080, '超宽影院比例', '电影级观感体验'),
];

/// 格式选择框里的一张卡片。
class FormatOption {
  const FormatOption(this.ext, this.name, this.desc, this.usage);

  final String ext;
  final String name;
  final String desc;
  final String usage;
}

const List<FormatOption> popularFormats = [
  FormatOption('.mp4', 'MP4 格式', '最常用的视频格式', '各种设备都能播'),
  FormatOption('.mkv', 'MKV 格式', '高清视频格式', '支持多音轨和字幕'),
  FormatOption('.mov', 'MOV 格式', '苹果生态格式', '苹果设备优选'),
  FormatOption('.gif', 'GIF 动图', '视频转循环动图', '自动压到 10MB 内'),
];

const List<FormatOption> otherFormats = [
  FormatOption('.avi', 'AVI 格式', '传统视频格式', '适合存档'),
  FormatOption('.flv', 'FLV 格式', '流媒体格式', '直播、点播'),
  FormatOption('.wmv', 'WMV 格式', 'Windows 格式', '老电脑兼容好'),
];

// ---------------------------------------------------------------------------
// 输出位置与命名
// ---------------------------------------------------------------------------

String _stamp(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 桌面上的输出目录名：`非丨尺寸_20261129_183005` / `非丨格式_…`。
String gaihuaFolderName({required bool resize, required DateTime now}) => '${resize ? '非丨尺寸' : '非丨格式'}_${_stamp(now)}';

/// 一个直接输出到桌面，多个新建目录（5.30.2 起改尺寸也一样；4.0 改尺寸一个也新建目录）。
bool gaihuaUsesFolder({required int count}) => count > 1;

/// 成品名：改尺寸 `名字_9x16.mp4`（比例写进名字，一看就知道改成了什么；冒号在访达里会变成斜杠，换成 x），
/// 转格式 `名字.gif`；重名或会盖掉原视频时加 `_1`、`_2`。[taken] 判断某个路径是否已被占用。
String gaihuaOutputPath(
  String input,
  String folder, {
  String? format,
  String? ratio,
  required bool Function(String) taken,
}) {
  assert((format == null) != (ratio == null), '转格式给 format，改尺寸给 ratio');
  final stem = p.basenameWithoutExtension(input);
  final ext = format ?? p.extension(input);
  final base = ratio == null ? stem : '${stem}_${ratio.replaceAll(':', 'x')}';
  var candidate = p.join(folder, '$base$ext');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i$ext');
  }
  return candidate;
}

// ---------------------------------------------------------------------------
// FFmpeg 参数
// ---------------------------------------------------------------------------

/// 统一画面：先把非方形像素（DV 等）还原成显示比例，并把奇数宽高裁成偶数（H.264 / yuv420p 不接受奇数）。
/// 手机竖拍的旋转由 FFmpeg 解码时自动转正。
const String _squarePixels = 'scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1';

/// 只取第一条真正的视频流（跳过内嵌封面图）和全部音轨，不带字幕、数据流
/// （带位图字幕的 MKV 转 MP4、带字幕的文件转 FLV/AVI/WMV 会因此失败）。
const List<String> _mapAll = ['-map', '0:V:0', '-map', '0:a?', '-sn', '-dn'];

/// FLV、AVI、WMV 只放得下一条音轨。
const List<String> _mapFirstAudio = ['-map', '0:V:0', '-map', '0:a:0?', '-sn', '-dn'];

bool _mp4Like(String output) => const {'.mp4', '.mov', '.m4v', '.3gp'}.contains(p.extension(output).toLowerCase());

/// 改尺寸：等比缩小后居中加黑边。H.264 高画质（crf 20、slow），音频直接拷贝。
/// 4.0 用 crf 17，码率低的原片放大后体积能翻三倍；crf 20 实测小两成，和原片的相似度 0.999，肉眼看不出差别。
///
/// 与 4.0 的差异：WebM 容器放不下 H.264，改用 VP9（4.0 这里会直接失败）；统一输出 yuv420p，保证各播放器能放；
/// 非方形像素先还原比例（否则成品带着原来的像素比例，显示时被拉宽）；保留全部音轨；
/// 不再固定 H.264 Level 4.2（2560×1080 超出该级别上限，由编码器按尺寸选择）。
/// [copyAudio] 为 false 时音频转 AAC：音频编码放不进目标容器时，执行层用它重试。
List<String> resizeArgs({
  required String input,
  required String output,
  required int width,
  required int height,
  bool copyAudio = true,
}) {
  final webm = p.extension(output).toLowerCase() == '.webm';
  return [
    '-y',
    '-loglevel',
    'error',
    '-i',
    input,
    ..._mapAll,
    '-vf',
    '$_squarePixels,scale=$width:$height:force_original_aspect_ratio=decrease,'
        'pad=$width:$height:(ow-iw)/2:(oh-ih)/2,setsar=1',
    if (webm) ...[
      '-c:v',
      'libvpx-vp9',
      '-crf',
      '24',
      '-b:v',
      '0',
      '-row-mt',
      '1',
      '-deadline',
      'good',
      '-cpu-used',
      '2',
    ] else ...[
      '-c:v',
      'libx264',
      '-preset',
      'slow',
      '-crf',
      '20',
      '-maxrate',
      '50M',
      '-bufsize',
      '50M',
      '-profile:v',
      'high',
    ],
    '-pix_fmt',
    'yuv420p',
    if (copyAudio) ...[
      '-c:a',
      'copy',
    ] else if (webm) ...[
      '-c:a',
      'libopus',
      '-b:a',
      '160k',
    ] else ...[
      '-c:a',
      'aac',
      '-b:a',
      '192k',
    ],
    if (_mp4Like(output)) ...['-movflags', '+faststart'],
    output,
  ];
}

/// 转格式（GIF 除外）：按目标格式选编码器（4.0 `VideoProcessThread`），音频 192k。
///
/// 与 4.0 的差异：奇数宽高、非方形像素先整理（否则 H.264 直接失败）；MP4/MKV/MOV 保留全部音轨；
/// WMV 的音频用 WMA、AVI 用 MP3（4.0 统一塞 AAC，Windows 自带播放器放 WMV 没声音）。
List<String> convertArgs({required String input, required String output}) {
  final ext = p.extension(output).toLowerCase();
  final video = switch (ext) {
    '.mp4' ||
    '.mkv' ||
    '.mov' ||
    '.flv' => ['-c:v', 'libx264', '-preset', 'medium', '-crf', '23', '-pix_fmt', 'yuv420p'],
    '.avi' => ['-c:v', 'mpeg4', '-q:v', '6'],
    _ => <String>[], // .wmv：沿用 FFmpeg 默认编码器（MS-MPEG4）
  };
  final audio = switch (ext) {
    '.wmv' => ['-c:a', 'wmav2', '-b:a', '192k'],
    '.avi' => ['-c:a', 'libmp3lame', '-b:a', '192k'],
    _ => ['-c:a', 'aac', '-b:a', '192k'],
  };
  return [
    '-y', '-loglevel', 'error', '-i', input, //
    ...(const {'.mp4', '.mkv', '.mov'}.contains(ext) ? _mapAll : _mapFirstAudio),
    '-vf', _squarePixels,
    ...video, ...audio,
    if (_mp4Like(output)) ...['-movflags', '+faststart'],
    output,
  ];
}

// ---------------------------------------------------------------------------
// GIF（4.0 gif_conversion.py）
// ---------------------------------------------------------------------------

/// GIF 必须严格小于 10MB（上传平台的限制）。
const int gifSizeLimitBytes = 10 * 1000 * 1000;

bool isWithinGifSizeLimit(int size, [int maxBytes = gifSizeLimitBytes]) => size < maxBytes;

class GifProfile {
  const GifProfile(this.fps, this.width, this.colors, this.bayerScale, this.label);

  final int fps;
  final int width;
  final int colors;
  final int bayerScale;
  final String label;
}

/// 依次尝试，越往后越小。
const List<GifProfile> defaultGifProfiles = [
  GifProfile(12, 540, 128, 5, 'balanced'),
  GifProfile(11, 520, 128, 5, 'balanced-small'),
  GifProfile(10, 480, 96, 5, 'smaller'),
  GifProfile(9, 440, 96, 4, 'compact-plus'),
  GifProfile(8, 420, 64, 4, 'compact'),
  GifProfile(6, 360, 48, 4, 'tight'),
  GifProfile(5, 320, 40, 3, 'tiny'),
  GifProfile(4, 280, 32, 3, 'last-resort'),
];

/// 所有档位都超过 10MB 时，截短时长再试（每档 3 次，每次再缩到 82%）。
const List<GifProfile> fallbackDurationProfiles = [
  GifProfile(4, 280, 32, 3, 'last-resort'),
  GifProfile(2, 240, 16, 3, 'duration-cap-small'),
  GifProfile(2, 200, 8, 2, 'duration-cap-ultra'),
];

/// 4.0 加壳导出的手机壳画布尺寸，转 GIF 时把壳外透明区域填成白色。
const int phoneMaskWidth = 1530;
const int phoneMaskHeight = 3036;

bool shouldApplyPhoneMask(int width, int height) =>
    (width - phoneMaskWidth).abs() <= 2 && (height - phoneMaskHeight).abs() <= 2;

const String _phoneMaskAlpha =
    'if(gt('
    'between(X,249,1281)*between(Y,66,2960)+'
    'between(X,64,1466)*between(Y,251,2775)+'
    'lte((X-249)*(X-249)+(Y-251)*(Y-251),34225)+'
    'lte((X-1281)*(X-1281)+(Y-251)*(Y-251),34225)+'
    'lte((X-249)*(X-249)+(Y-2775)*(Y-2775),34225)+'
    'lte((X-1281)*(X-1281)+(Y-2775)*(Y-2775),34225)+'
    'between(X,50,80)*between(Y,585,700)+'
    'between(X,50,78)*between(Y,1040,1195)+'
    'between(X,50,78)*between(Y,1275,1435)+'
    'between(X,1450,1480)*between(Y,925,1235),0),255,0)';

/// GIF 的画面处理（调色板两遍共用）：取第一条真正的视频流，时间从 0 开始，还原像素比例，抽帧、缩放。
///
/// 带透明通道的视频（加壳导出的透明 ProRes）垫白底；4.0 加壳画布尺寸但没有透明通道的，按 4.0 的手机壳形状把壳外填白。
/// 比档位宽度还窄的视频不放大（4.0 会放大，既糊又占体积）。[durationLimit] 为截短后的时长。
String _gifPrepare({
  required int width,
  required int height,
  required GifProfile profile,
  required bool alpha,
  double? durationLimit,
}) {
  final trim = durationLimit == null ? '' : ',trim=duration=${durationLimit.toStringAsFixed(3)}';
  final base = '[0:V:0]setpts=PTS-STARTPTS$trim,scale=trunc(iw*sar/2)*2:ih,setsar=1,fps=${profile.fps}';
  final scale = "scale='min(${profile.width},iw)':-1:flags=lanczos";
  if (alpha) {
    return '$base,format=rgba[fg];color=c=white:s=${width}x$height:r=${profile.fps}[bg];'
        '[bg][fg]overlay=shortest=1,$scale';
  }
  if (shouldApplyPhoneMask(width, height)) {
    return "$base,format=rgba,geq=r='r(X,Y)':g='g(X,Y)':b='b(X,Y)':a='$_phoneMaskAlpha'[fg];"
        'color=c=white:s=${width}x$height:r=${profile.fps}[bg];'
        '[bg][fg]overlay=shortest=1,$scale';
  }
  return '$base,$scale';
}

/// 第一遍：生成调色板。分两遍（先出调色板，再按调色板出 GIF），不必像一条命令那样把整段画面攒在内存里等调色板
/// （实测 16 秒素材一条命令要 190MB，长录屏会耗尽内存）。
List<String> gifPaletteArgs({
  required String input,
  required String palette,
  required int width,
  required int height,
  required GifProfile profile,
  bool alpha = false,
  double? durationLimit,
  double startOffset = 0,
}) => [
  '-y',
  '-hide_banner',
  '-loglevel',
  'error',
  ..._gifReadLimit(durationLimit, startOffset),
  '-i',
  input,
  '-filter_complex',
  '${_gifPrepare(width: width, height: height, profile: profile, alpha: alpha, durationLimit: durationLimit)},'
      'format=rgb24,palettegen=max_colors=${profile.colors}:reserve_transparent=0',
  '-frames:v',
  '1',
  '-update',
  '1',
  palette,
];

/// 第二遍：按调色板生成 GIF。
List<String> gifArgs({
  required String input,
  required String palette,
  required String output,
  required int width,
  required int height,
  required GifProfile profile,
  bool alpha = false,
  double? durationLimit,
  double startOffset = 0,
}) => [
  '-y',
  '-hide_banner',
  '-loglevel',
  'error',
  ..._gifReadLimit(durationLimit, startOffset),
  '-i',
  input,
  '-i',
  palette,
  '-filter_complex',
  '${_gifPrepare(width: width, height: height, profile: profile, alpha: alpha, durationLimit: durationLimit)},'
      'format=rgb24[x];[x][1:v]paletteuse=dither=bayer:bayer_scale=${profile.bayerScale}',
  '-loop',
  '0',
  output,
];

/// 截短时只读需要的那一段（画面晚于文件起点开始时多读这段偏移，再留 1 秒余量），不必解码整个文件。
List<String> _gifReadLimit(double? durationLimit, double startOffset) =>
    durationLimit == null ? const [] : ['-t', (durationLimit + math.max(0, startOffset) + 1).toStringAsFixed(3)];

/// 按最后一次的体积估算能保留多长（留 8% 余量），至少 1 秒。
double gifDurationCap(double sourceDuration, int observedSize, [int maxBytes = gifSizeLimitBytes]) {
  if (sourceDuration <= 0 || observedSize <= 0) return 1.0;
  final ratio = maxBytes / observedSize;
  return math.max(1.0, math.min(sourceDuration, sourceDuration * ratio * 0.92));
}

/// 第 [index]（从 1 开始）档的进度区间：第一档 5→78%，其余档平分 78→95%。
(int, int) gifProfileProgressBounds(int index) {
  if (index == 1) return (5, 78);
  final remaining = math.max(1, defaultGifProfiles.length - 1);
  final start = 78 + ((index - 2) / remaining * 17).toInt();
  final end = 78 + ((index - 1) / remaining * 17).toInt();
  return (math.min(start, 95), math.min(end, 95));
}

/// 截短时长阶段第 [attempt]（从 0 开始，共 [total] 次）的进度区间（95~99%，单调递增）。
(int, int) gifFallbackProgressBounds(int attempt, [int total = 9]) {
  final n = math.max(1, total);
  final start = 95 + (math.min(attempt, n) * 4 / n).floor();
  final end = 95 + (math.min(attempt + 1, n) * 4 / n).floor();
  return (math.min(start, 99), math.min(end, 99));
}

String formatMegabytes(int bytes) => '${(bytes / 1000 / 1000).toStringAsFixed(2)}MB';

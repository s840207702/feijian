import 'package:path/path.dart' as p;

/// 觅音：视频提取音频、音频格式转换。参数与旧版 `miyin_tab.py` 保持一致。

/// 觅音的两种模式。
enum MiyinMode {
  extractAudio('提取音频'),
  convertAudio('格式转换');

  const MiyinMode(this.label);
  final String label;
}

/// 格式转换可选的目标格式，分组与旧版格式选择对话框相同。
enum AudioFormat {
  mp3('MP3', '.mp3', '常用', '最常用的音频格式 · 320kbps'),
  aac('AAC', '.aac', '常用', '高质量有损压缩 · 320kbps'),
  m4a('M4A', '.m4a', '常用', 'Apple 设备优选 · 256kbps'),
  flac('FLAC', '.flac', '无损', '开源无损压缩'),
  wav('WAV', '.wav', '无损', '原始无损音频'),
  alac('ALAC', '.m4a', '无损', 'Apple 无损格式'),
  ogg('OGG', '.ogg', '专业', 'Ogg Vorbis · 320kbps'),
  opus('OPUS', '.opus', '专业', '新一代开源编码 · 128kbps');

  const AudioFormat(this.label, this.extension, this.group, this.description);

  final String label;

  /// 输出扩展名。ALAC 旧版用 `.alac` 扩展名配 iPod 容器，播放器普遍不认，
  /// 新版改成标准的 `.m4a`。
  final String extension;
  final String group;
  final String description;
}

/// 视频提取音频：输出 44.1kHz 双声道 16-bit WAV。
///
/// 返回不含 `ffmpeg` 本身、也不含进度参数的参数列表，进度参数由执行层追加。
/// 声音按原片的时间对齐：音轨比画面晚开始时在开头补静音，导出的 WAV 放回剪辑软件与画面对得上
/// （旧版直接输出音轨，开头的空白被吃掉，声音会提前）。超过 4GB 时自动改用 RF64（约 6.8 小时以上）。
///
/// 5.33.0：可以存成别的格式（[format]，MP3、M4A、FLAC 等），编码参数和格式转换相同，开头照样补静音对齐。
List<String> extractAudioArgs({required String input, required String output, AudioFormat? format, int? sourceBits}) {
  const align = 'aresample=async=1:first_pts=0';
  if (format == null || format == AudioFormat.wav) {
    return [
      '-y', '-i', input, '-vn', '-sn', '-dn', //
      '-af', align,
      '-acodec', 'pcm_s16le', '-ar', '44100', '-ac', '2', '-rf64', 'auto', output,
    ];
  }
  final codec = _codecArgs(format, sourceBits);
  // 编码参数自带滤镜（OPUS 换声道布局）时接在对齐后面，两个 -af 只会生效后一个。
  final af = codec.indexOf('-af');
  final filters = af < 0 ? align : '$align,${codec[af + 1]}';
  final rest = af < 0 ? codec : [...codec.sublist(0, af), ...codec.sublist(af + 2)];
  return ['-y', '-i', input, '-vn', '-sn', '-dn', '-af', filters, ...rest, output];
}

/// 音频格式转换。[sourceBits] 是源音频的位深（ffprobe 读不到时按 16 位）。
///
/// 有损格式沿用旧版参数（44.1kHz 双声道，MP3/AAC/OGG 320kbps）。
/// 无损格式（FLAC、WAV、ALAC）保留源采样率和声道，位深超过 16 位的保留 24 位；
/// 旧版统一转成 44.1kHz 双声道 16 位，96kHz 或 5.1 声道的素材“无损”转换后会丢失信息。
/// 比旧版多了 `-vn -sn -dn`：MP3 里的封面图会被 FFmpeg 当成视频流，转 WAV、FLAC 等格式时会报错；字幕、数据流同理。
List<String> convertAudioArgs({
  required String input,
  required String output,
  required AudioFormat format,
  int? sourceBits,
}) => ['-y', '-i', input, '-vn', '-sn', '-dn', ..._codecArgs(format, sourceBits), '-map_metadata', '0', output];

List<String> _codecArgs(AudioFormat format, int? sourceBits) {
  final hiRes = (sourceBits ?? 16) > 16;
  return switch (format) {
    AudioFormat.m4a => ['-c:a', 'aac', '-b:a', '256k', '-movflags', '+faststart'],
    AudioFormat.alac => ['-c:a', 'alac', '-sample_fmt', hiRes ? 's32p' : 's16p', '-f', 'ipod'],
    AudioFormat.flac => ['-c:a', 'flac', '-sample_fmt', hiRes ? 's32' : 's16'],
    AudioFormat.wav => ['-c:a', hiRes ? 'pcm_s24le' : 'pcm_s16le', '-rf64', 'auto'],
    // libopus 不接受 5.1(side) 这类布局，先换成它支持的同声道数布局（5.1(side) → 5.1）。
    AudioFormat.opus => [
      '-af', 'aformat=channel_layouts=mono|stereo|3.0|quad|5.0|5.1|6.1|7.1', //
      '-c:a', 'libopus', '-b:a', '128k', '-vbr', 'on', '-compression_level', '10',
    ],
    AudioFormat.mp3 => _generic('libmp3lame'),
    AudioFormat.aac => _generic('aac'),
    AudioFormat.ogg => _generic('libvorbis'),
  };
}

List<String> _generic(String codec) => ['-acodec', codec, '-ar', '44100', '-ab', '320k', '-ac', '2'];

/// 输出文件名（不含扩展名）。
///
/// 转换模式下扩展名变了，会标注原格式，例如 `采访 (原格式_wav)`，与旧版一致。
/// `.m4a` 转 ALAC 扩展名不变，标注 `(ALAC)`，与原来的 AAC 文件区分开。
String miyinOutputBaseName({required String input, required MiyinMode mode, AudioFormat? format, p.Context? context}) {
  final ctx = context ?? p.context;
  final name = ctx.basenameWithoutExtension(input);
  if (mode == MiyinMode.extractAudio) return name;

  final target = (format ?? (throw ArgumentError('格式转换必须指定 format'))).extension;
  final originalExt = ctx.extension(input).toLowerCase();
  if (originalExt == target) return format == AudioFormat.alac ? '$name (ALAC)' : name;
  return '$name (原格式_${originalExt.replaceFirst('.', '')})';
}

/// 觅音输出扩展名。
/// 提取音频没给格式时是 WAV（5.33.0 起提取也能选格式）。
String miyinOutputExtension(MiyinMode mode, AudioFormat? format) =>
    mode == MiyinMode.extractAudio ? (format?.extension ?? '.wav') : format!.extension;

/// 批量导出目录前缀。
const String miyinBatchFolderPrefix = '非丨觅音导出';

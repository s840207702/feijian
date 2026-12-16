import 'dart:math' as math;

/// HDR 画面的两种传输特性（ffprobe 的 `color_transfer`）。iPhone 默认拍的是 HLG。
enum HdrTransfer {
  /// HLG：普通白色大约在信号的 75% 处，再往上是高光。
  hlg('arib-std-b67', 0.75),

  /// PQ（HDR10、杜比视界的一部分）：普通白色（203 尼特）大约在信号的 58% 处。
  pq('smpte2084', 0.58);

  const HdrTransfer(this.ffmpegName, this.white);

  final String ffmpegName;

  /// 普通白色在这种信号里的位置：水印图是普通画面，叠上去之前按它压暗，否则在 HDR 屏幕上会亮得刺眼。
  final double white;

  static HdrTransfer? of(String? colorTransfer) => values.where((t) => t.ffmpegName == colorTransfer).firstOrNull;
}

/// 把 HDR 画面（[hdr]）转成普通画面（BT.709、8 位）的滤镜，接在解码之后、其他处理之前。
///
/// 先还原成线性光，换到普通色域，再把超出普通白色的高光压回来（mobius：中间调基本不动，只收高光），最后编回普通的伽马。
/// 不转的话 HDR 画面被当成普通画面，看着发灰。要 FFmpeg 带 zscale（libzimg），用之前先试，见 [hdrToSdrTestArgs]。
///
/// * 开头先裁成偶数尺寸：奇数尺寸转不了 4:2:0；
/// * 再把色彩标记写全（[hdrTagFilter]）：不少文件只标了传输特性、没标色域和矩阵，zscale 会报“找不到转换路径”；
/// * 结尾去掉 HDR 的亮度信息（母版亮度、最大亮度）：留着的话播放器会把普通画面再当 HDR 处理一遍。
///
/// 参数是拿普通画面转成 HLG / PQ 再转回来校的（和原画面平均差 3 个色阶）；没有用真实的 iPhone HDR 素材校过。
String hdrToSdrFilter(HdrTransfer hdr) =>
    'crop=trunc(iw/2)*2:trunc(ih/2)*2,${hdrTagFilter(hdr)},'
    'zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=mobius:desat=0,'
    'zscale=t=bt709:m=bt709:r=tv,format=yuv420p,$_dropHdrLevels';

const String _dropHdrLevels =
    'sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA,sidedata=mode=delete:type=CONTENT_LIGHT_LEVEL';

/// 把 HDR 的色彩标记写全（BT.2020 色域和矩阵、[hdr] 的传输特性）。
/// 保留 HDR 时也用：新版 FFmpeg 的编码器以画面自己带的标记为准，画面上缺的话命令行给的也写不进成片。
String hdrTagFilter(HdrTransfer hdr) =>
    'setparams=color_primaries=bt2020:color_trc=${hdr.ffmpegName}:colorspace=bt2020nc';

/// 保留 HDR 又改了画面（叠水印）时去掉杜比视界的逐帧信息：它是照原画面算的，留着反而不对；成片按普通 HDR 播放。
const String dropDolbyVisionFilter =
    'sidedata=mode=delete:type=DOVI_RPU_BUFFER,sidedata=mode=delete:type=DOVI_METADATA';

/// HDR 素材转换前先缩到刚好盖住 [width]×[height]（只缩不放）：转换是按 32 位浮点算的，
/// 4K 一帧约 100 MB，成片只有 1080p 时按 4K 算白占 4 倍的内存和时间（混剪里一条成片可能有十几段）。
String hdrShrinkFilter(int width, int height) {
  final f = 'max($width/iw,$height/ih)';
  return "scale=w='if(lt($f,1),ceil(iw*$f/2)*2,iw)':h='if(lt($f,1),ceil(ih*$f/2)*2,ih)'";
}

/// 测试 [hdrToSdrFilter] 能不能用（FFmpeg 没带 zscale 时会报错）。
List<String> hdrToSdrTestArgs() => [
  '-f',
  'lavfi',
  '-i',
  'nullsrc=s=64x64:d=0.2,format=yuv420p10le',
  '-vf',
  hdrToSdrFilter(HdrTransfer.hlg),
  '-f',
  'null',
  '-',
];

/// 测试能不能出 HDR 成片：[encoder] 的 H.265 编不编得了 10 位（只编得了 8 位的会报错，不会悄悄降成 8 位）。
List<String> hdrEncoderTestArgs(String hevcEncoderName) => [
  '-f',
  'lavfi',
  '-i',
  'nullsrc=s=256x256:d=1',
  '-pix_fmt',
  'yuv420p10le',
  '-c:v',
  hevcEncoderName,
  '-profile:v',
  'main10',
  '-f',
  'null',
  '-',
];

/// 一路视频重新编码时“给多少数据”的依据：成片的尺寸、帧率，原片的码率和格式。
///
/// 5.16 之前硬件编码一律 5 Mbps：低码率的成片被拉大好几倍，4K 高码率的素材被压糊。实测（8 类真实素材，
/// VMAF 打分）后改成“封顶的恒定画质”：
///
/// * 能按画质编码的（CPU 的 CRF、Apple 芯片上 VideoToolbox 的 `-q:v`）按画质来：画面简单的自动少用，复杂的自动多给；
/// * 再设一个跟原片挂钩的上限 [cap]，成片不会比原片大出一截；
/// * 不能按画质编码的硬件编码器（Windows 的几种、Intel Mac 的 VideoToolbox）用 [target]：按画面大小给，同样不超过上限。
///
/// 上限不是“原片的 1.2 倍”这么简单：实测原片是 AV1（B 站、YouTube 下载的常见）时，H.264 压到同样的码率
/// 画质从 97 分掉到 64 分——原片的格式效率更高，换成 H.264 必须多给。所以按格式放宽，见 [cap]。
class VideoRate {
  const VideoRate({
    required this.width,
    required this.height,
    this.fps,
    this.sourceBitRate,
    this.sourceCodec,
    this.hardwareQuality = false,
    this.sampledBitRate,
    bool hevc = false,
    this.hdr,
  }) : hevc = hevc || hdr != null;

  /// 成片的宽高和帧率（读不到帧率按 30 算）。
  final int width;
  final int height;
  final double? fps;

  /// 原片画面的码率（比特每秒）和编码名（ffprobe 的 `codec_name`）。多个素材拼成一条时取其中上限最高的那个。
  final int? sourceBitRate;
  final String? sourceCodec;

  /// 硬件编码器能按画质编码（Apple 芯片的 VideoToolbox）。
  final bool hardwareQuality;

  /// 按画质试编几小段估出来的码率：超过 [cap] 时硬件编码改成按上限的码率编（VideoToolbox 的画质模式自己封不了顶）。
  final int? sampledBitRate;

  /// 成片用 H.265（HEVC）而不是 H.264：同样的画质码率少四分之一左右（VideoToolbox 实测 25%~27%），
  /// 老设备和个别剪辑软件放不了，所以是可选的。
  final bool hevc;

  /// 成片保留 HDR（10 位 H.265，带原来的色彩标记）：原片是 HDR 的水印、分割用。H.264 装不了 HDR，所以一定是 H.265。
  final HdrTransfer? hdr;

  /// 成片的像素格式：保留 HDR 时是 10 位。
  String get pixelFormat => hdr == null ? 'yuv420p' : 'yuv420p10le';

  /// H.265 达到同样画质要的码率是 H.264 的多少：按画面大小给的码率和上限都乘它。
  static const double hevcShare = 0.75;
  double get _share => hevc ? hevcShare : 1;

  double get _pixelsPerSecond {
    final f = fps;
    // 尺寸、帧率读错了（0、负数、NaN）也给出一个能用的数。
    final pixels = width > 0 && height > 0 ? width * height : 1920 * 1080;
    return pixels * (f == null || !f.isFinite || f <= 0 ? 30.0 : f.clamp(24.0, 60.0));
  }

  /// 按画面大小给的码率：每像素 0.08 比特，1080p 30 帧约 5 Mbps（和以前一样），4K 30 帧约 20 Mbps。
  int get standard => (_pixelsPerSecond * 0.08 * _share).round().clamp(1000000, 80000000);

  /// 换成 H.264 后要达到原片的画质，码率得是原片的多少倍。
  static double codecFactor(String? codec) => switch (codec) {
    'av1' || 'vvc' => 4,
    'hevc' || 'vp9' => 2.5,
    _ => 1.5,
  };

  /// 上限的上下界：再低编码器不好好干活，再高 FFmpeg 的缓冲参数（上限的两倍）装不下。
  static const int minCap = 300000;
  static const int maxCap = 400000000;

  /// 成片码率的上限：原片码率 × 格式系数；不低于每像素 0.015 比特（太低时硬件编码器在切换画面处会糊）。
  /// 不知道原片码率时为 null（不封顶）。
  int? get cap {
    final source = sourceBitRate;
    if (source == null || source <= 0) return null;
    final wanted = math.min(source, maxCap) * codecFactor(sourceCodec);
    return (math.max(wanted, _pixelsPerSecond * 0.015) * _share).round().clamp(minCap, maxCap);
  }

  /// 只能按码率编码的硬件编码器用的目标码率。
  int get target => math.min(standard, cap ?? standard);

  /// 试编估出来的码率超过了上限。
  bool get overCap {
    final sampled = sampledBitRate, limit = cap;
    return sampled != null && limit != null && sampled > limit;
  }

  /// 值不值得先试编：上限比“按画面大小给的码率”的两倍还高时（相机直出、高码率素材），按画质编出来不会超，不用试。
  /// 保留 HDR 的不试编：试编是按 8 位编的，估出来的和 10 位成片对不上（HDR 素材本来码率就高，一般也不会超）。
  bool get worthSampling => hdr == null && hardwareQuality && cap != null && cap! < standard * 2;

  VideoRate withSample(int? bitRate) => VideoRate(
    width: width,
    height: height,
    fps: fps,
    sourceBitRate: sourceBitRate,
    sourceCodec: sourceCodec,
    hardwareQuality: hardwareQuality,
    sampledBitRate: bitRate,
    hevc: hevc,
    hdr: hdr,
  );
}

/// VideoToolbox 画质模式的 `-q:v`（1~100，越大越好）。实测和 CPU 编码的 CRF 大致对应：
/// CRF 23 ≈ 65（VMAF 约 93~97，和以前 5 Mbps 在 1080p 上的画质相当），CRF 20 及以下 ≈ 70（约 95~98）。
///
/// H.265 用同样的数：实测同一个 `-q:v` 下画质和 H.264 相差不到 0.5 分，码率少四分之一
/// （调低 5 的话码率能少一半，但画质掉 2 分，不值）。
int videoToolboxQuality(int crf) => crf >= 23 ? 65 : 70;

/// 试编一小段估码率的参数：从 [seconds] 起编 [duration] 秒，不带声音，写到 [output]（用完删掉）。
List<String> rateSampleArgs({
  required String input,
  required String output,
  required double seconds,
  required double duration,
  required int quality,
  bool hevc = false,
}) => [
  '-y',
  '-loglevel',
  'error',
  '-ss',
  seconds.toStringAsFixed(3),
  '-i',
  input,
  // 放在输入后面：限制的是编出来的时长。
  '-t',
  duration.toStringAsFixed(3),
  '-map',
  '0:V:0',
  '-an',
  '-vf',
  'scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p',
  '-c:v',
  hevc ? 'hevc_videotoolbox' : 'h264_videotoolbox',
  '-q:v',
  '$quality',
  output,
];

/// 试编哪几段：20%、50%、80% 处各 [length] 秒。不到 8 秒的视频不试（返回空）。
List<({double seconds, double duration})> rateSamplePoints(double total, {double length = 3}) {
  if (!total.isFinite || total < 8) return const [];
  return [
    for (final at in const [0.2, 0.5, 0.8]) (seconds: math.max(0, total * at - length / 2), duration: length),
  ];
}

/// 测试硬件编码器能不能按画质编码的参数（Intel Mac 的 VideoToolbox 不支持 `-q:v`，会直接报错）。
List<String> hardwareQualityTestArgs({bool hevc = false}) => [
  '-f',
  'lavfi',
  '-i',
  'nullsrc=s=256x256:d=1',
  '-c:v',
  hevc ? 'hevc_videotoolbox' : 'h264_videotoolbox',
  '-q:v',
  '65',
  '-f',
  'null',
  '-',
];

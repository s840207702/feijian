import 'dart:math' as math;
import 'dart:typed_data';

import 'keyframes.dart';

/// 一个媒体文件的探测结果。
class ProbeResult {
  const ProbeResult({
    required this.duration,
    required this.hasAudio,
    required this.hasVideo,
    this.width,
    this.height,
    this.frameRate,
    this.videoCodec,
    this.audioCodec,
    this.videoStartOffset = 0,
    this.videoDuration,
    this.rotation = 0,
    this.sampleAspect = 1,
    this.audioBits,
    this.audioChannels,
    this.audioSampleRate,
    this.pixelFormat,
    this.videoBitRate,
    this.colorTransfer,
    this.tags = const {},
  });

  final Duration? duration;
  final bool hasAudio;
  final bool hasVideo;

  /// 第一条视频流的尺寸和帧率（ffprobe 的 `r_frame_rate`，例如 `30000/1001`）。
  final int? width;
  final int? height;
  final String? frameRate;

  /// 第一条视频 / 音频流的编码名（ffprobe 的 `codec_name`，例如 `h264`、`aac`）。
  final String? videoCodec;
  final String? audioCodec;

  /// 第一条视频流比文件起点晚开始多少秒（视频流 start_time − 文件 start_time）。
  /// 例如有的 WMV 画面从 0.046 秒开始；按帧精确切分时要加上这个偏移。
  final double videoStartOffset;

  /// 视频流本身的时长（秒）。容器时长取的是最长的一条流，音轨比画面长时会比它长。
  final double? videoDuration;

  /// 画面旋转角度（手机竖拍常以横屏编码 + 旋转 90° 保存）。FFmpeg 解码时会自动转正。
  final int rotation;

  /// 第一条视频流的像素格式（例如 `yuv420p`、带透明通道的 ProRes 4444 是 `yuva444p12le`）。
  final String? pixelFormat;

  /// 画面的码率（比特每秒）。视频流自己没写时（MKV、WebM 常见）用整个文件的码率减去其他流的估一个；都没有为 null。
  /// 重新编码时拿它封顶：成片不比原片大出一截，见 core 的 `VideoRate`。
  final int? videoBitRate;

  /// 画面的传输特性（ffprobe 的 `color_transfer`）：`arib-std-b67`（HLG）、`smpte2084`（PQ）是 HDR。
  final String? colorTransfer;

  /// 文件里的说明信息（ffprobe 的 format tags）：抖音下载的文件 `comment` 里有视频编号，iPhone 拍的有拍摄地点。
  final Map<String, String> tags;

  /// HDR 画面（iPhone 默认拍的就是 HLG）。
  bool get isHdr => colorTransfer == 'arib-std-b67' || colorTransfer == 'smpte2084';

  /// 画面带透明通道。
  bool get hasAlpha {
    final f = pixelFormat ?? '';
    return f.startsWith('yuva') ||
        f.contains('rgba') ||
        f.contains('argb') ||
        f.contains('bgra') ||
        f.contains('abgr') ||
        f.startsWith('ya') ||
        f.startsWith('gbrap');
  }

  /// 第一条音频流的位深（无损音频的 `bits_per_raw_sample`，PCM 的 `bits_per_sample`）；有损音频没有，为 null。
  final int? audioBits;

  /// 第一条音频流的声道数、采样率；读不到时为 null。
  final int? audioChannels;
  final int? audioSampleRate;

  /// 像素宽高比（SAR），例如 DV 素材 720×576 + 64:45。1 表示正方形像素。
  final double sampleAspect;

  /// 实际显示的宽高：按像素宽高比还原、按旋转转正，取偶数。
  int? get displayWidth => _display().$1;
  int? get displayHeight => _display().$2;

  (int?, int?) _display() {
    final w = width, h = height;
    if (w == null || h == null || w <= 0 || h <= 0) return (null, null);
    int even(double v) => math.max(2, (v / 2).round() * 2);
    final dw = even(w * (sampleAspect > 0 ? sampleAspect : 1)), dh = even(h.toDouble());
    return rotation % 180 == 0 ? (dw, dh) : (dh, dw);
  }
}

/// 一次 FFmpeg 运行的结果。
class RunResult {
  const RunResult({required this.exitCode, required this.cancelled, required this.log});

  final int exitCode;
  final bool cancelled;

  /// stderr 的最后若干行，失败时给用户看。
  final String log;

  bool get ok => exitCode == 0 && !cancelled;
}

/// 取消信号。
class CancelToken {
  final List<void Function()> _listeners = [];
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }
}

/// 一张图片的信息。
class PictureInfo {
  const PictureInfo({
    required this.width,
    required this.height,
    this.hasAlpha = false,
    this.tileGrid,
    this.displayP3 = false,
  });

  /// 像素宽高（手机竖拍的照片可能还没转正，判断大小时看长边）。
  final int width;
  final int height;

  /// 带透明通道。
  final bool hasAlpha;

  /// HEIC / AVIF 大图切成小块存时，整张图是文件里的第几组（FFmpeg 的 `0:g:n`）；不是切块存的为 null。
  final int? tileGrid;

  /// Display P3 广色域（iPhone 照片、Mac 截图），转换时要换算成 sRGB。
  final bool displayP3;

  int get longEdge => math.max(width, height);
}

/// 读图片信息。只有桌面端的执行层实现；拿不到时按普通图片处理。
abstract interface class ImageProber {
  Future<PictureInfo> probeImage(String path);
}

/// 可选能力：读取视频关键帧时间（无损快切用）。执行器实现了它才能无损快切，否则一律重新编码。
abstract interface class KeyframeReader {
  /// 第一条视频流的关键帧。
  Future<Keyframes> keyframes(String path);
}

/// 可选能力：把 ffmpeg 解出的原始画面逐帧交给调用方（镜头检测用）。
abstract interface class FrameStreamer {
  /// [args] 是输入和滤镜参数（不含输出），输出固定为 rawvideo 写到标准输出；
  /// 每凑够 [frameBytes] 字节调用一次 [onFrame]（同一个缓冲区会被复用，需要的话自己复制）。
  Future<RunResult> streamFrames(
    List<String> args, {
    required int frameBytes,
    required void Function(Uint8List frame) onFrame,
    CancelToken? cancel,
  });
}

/// 平台边界：怎么真正跑 FFmpeg。
abstract interface class MediaExecutor {
  /// 用一句话说明 ffmpeg 来自哪里，例如“内置 /Applications/…”。
  String get description;

  /// 检查 ffmpeg 能否运行，返回版本行；不可用时返回 null。
  Future<String?> version();

  Future<ProbeResult> probe(String path);

  /// [args] 不含 `ffmpeg` 本身，也不含进度参数。
  /// [totalDuration] 已知时，[onProgress] 会收到 0~1 的进度。
  /// [onLog] 收到 stderr 的每一行（例如镜头检测要读完整日志）。
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double progress)? onProgress,
    void Function(String line)? onLog,
    CancelToken? cancel,
  });
}

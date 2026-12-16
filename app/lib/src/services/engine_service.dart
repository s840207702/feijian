import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// 一批导出用的编码方式，见 [EngineService.encodePlan]。
///
/// `keepHdr`：这台机器出得了 HDR 成片（10 位 H.265）；这时 `hdrEncoder` 是出 HDR 成片用的编码器（硬件编不了 10 位就是 CPU），
/// `hdrQuality` 是它能不能按画质编。`toSdr`：能把 HDR 画面转成普通画面。原片是 HDR 时怎么办见 [hdrFor]。
typedef EncodePlan = ({
  H264Encoder encoder,
  bool hardwareQuality,
  bool keepHdr,
  H264Encoder hdrEncoder,
  bool hdrQuality,
  bool toSdr,
});

/// 一条原片怎么处理：`keep` 不为空就保留 HDR 出成片，否则 `toSdr` 不为空时转成普通画面；都为空就照旧。
/// `encoder` 是这一条该用的编码器。
typedef HdrChoice = ({HdrTransfer? keep, HdrTransfer? toSdr, H264Encoder encoder});

/// 全局唯一的执行层入口：根据平台选择 [MediaExecutor]，并持有共享的任务队列。
class EngineService {
  EngineService._(this.executor, this.queue, this.version, this.unavailableReason);

  /// 桌面端可用时非空。
  final MediaExecutor? executor;
  final JobQueue? queue;

  /// ffmpeg 版本行。
  final String? version;

  /// 不可用时给用户看的原因。
  final String? unavailableReason;

  bool get isAvailable => executor != null && version != null;

  /// 随包 ffmpeg 的路径（yt-dlp 合并音视频时要用）；不是本地进程实现时为 null。
  String? get ffmpegPath => switch (executor) {
    final ProcessMediaExecutor e => e.binaries.ffmpeg,
    _ => null,
  };

  late final EncoderProbe? _encoderProbe = executor == null ? null : EncoderProbe(executor!);

  /// 可用的 H.264 编码器：优先硬件编码（Windows：NVIDIA > AMD > Intel；macOS：VideoToolbox），否则 CPU。
  /// 首次调用会试编一小段，之后用缓存。
  Future<H264Encoder> h264Encoder() async {
    final probe = _encoderProbe;
    if (probe == null) return H264Encoder.x264;
    final candidates = hardwareEncoderCandidates(isWindows: Platform.isWindows, isMacOS: Platform.isMacOS);
    final name = await probe.detect(
      candidates: [for (final e in candidates) e.ffmpegName],
      testArgs: (n) => encoderTestArgs(H264Encoder.values.firstWhere((e) => e.ffmpegName == n)),
    );
    return H264Encoder.values.firstWhere((e) => e.ffmpegName == name, orElse: () => H264Encoder.x264);
  }

  static int _sampleSerial = 0;
  static bool _sampleDirSwept = false;

  late final EncoderProbe? _qualityProbe = executor == null ? null : EncoderProbe(executor!);
  late final EncoderProbe? _hevcQualityProbe = executor == null ? null : EncoderProbe(executor!);

  late final EncoderProbe? _x265TenBitProbe = executor == null ? null : EncoderProbe(executor!);
  late final EncoderProbe? _toSdrProbe = executor == null ? null : EncoderProbe(executor!);

  Future<bool> _works(EncoderProbe? probe, List<String> args) async =>
      probe != null && (await probe.detect(candidates: const ['ok'], testArgs: (_) => args, fallback: '')) == 'ok';

  /// 能不能出 HDR 成片：CPU 的 libx265 编得了 10 位才算（它是硬件编码失败时的退路）。
  Future<bool> keepHdrUsable() => _works(_x265TenBitProbe, hdrEncoderTestArgs(H264Encoder.x264.hevcName));

  late final EncoderProbe? _hardwareTenBitProbe = executor == null ? null : EncoderProbe(executor!);

  /// 能不能把 HDR 画面转成普通画面（FFmpeg 带不带 zscale）。
  Future<bool> toSdrUsable() => _works(_toSdrProbe, hdrToSdrTestArgs());

  late final EncoderProbe? _transparentProbe = executor == null ? null : EncoderProbe(executor!);

  /// 透明视频（加壳）怎么编：先试 Mac 的硬件 HEVC 带透明（按画质，再按码率），都不行用 ProRes。试编一次，之后用缓存。
  Future<TransparentEncoding> transparentEncoding() async {
    final probe = _transparentProbe;
    if (probe == null) return TransparentEncoding.prores;
    final name = await probe.detect(
      candidates: [TransparentEncoding.hevcQuality.name, TransparentEncoding.hevcBitrate.name],
      testArgs: (n) => transparentTestArgs(TransparentEncoding.byName(n)),
      fallback: TransparentEncoding.prores.name,
    );
    return TransparentEncoding.byName(name);
  }

  /// [transfer]（探测到的 `color_transfer`）是 HDR 的原片怎么处理：
  /// * [keep] 为 true（水印、分割：一条原片出一条成片）：能出 HDR 成片就保留，颜色和原片一样；
  /// * 否则（混剪：要和别的画面拼在一起）或保留不了：转成普通画面；
  /// * 这台机器两样都做不了：照旧（画面会发灰）。
  /// 不是 HDR 的原片什么都不做。
  HdrChoice hdrFor(EncodePlan plan, String? transfer, {required bool keep}) {
    final hdr = HdrTransfer.of(transfer);
    if (hdr == null) return (keep: null, toSdr: null, encoder: plan.encoder);
    if (keep && plan.keepHdr) return (keep: hdr, toSdr: null, encoder: plan.hdrEncoder);
    return (keep: null, toSdr: plan.toSdr ? hdr : null, encoder: plan.encoder);
  }

  /// 这一批导出怎么编，开始时定一次、整批都用它（中途改开关不会前后两半不一样）：
  ///
  /// * `encoder`：就是 [h264Encoder]。成片一律 H.264（5.45.0 去掉了 H.265 选项：哪儿都能放，不用用户操心）；
  /// * `hardwareQuality`：硬件编码器能不能按画质编码，只有 Apple 芯片上的 VideoToolbox 可以（Intel Mac 会报错）。
  Future<EncodePlan> encodePlan() async {
    final encoder = await h264Encoder();
    final keepHdr = await keepHdrUsable(), toSdr = await toSdrUsable();
    final probe = _qualityProbe;
    var hardwareQuality = false;
    if (probe != null && Platform.isMacOS && encoder == H264Encoder.videoToolbox) {
      final name = await probe.detect(
        candidates: const ['quality'],
        testArgs: (_) => hardwareQualityTestArgs(),
        fallback: '',
      );
      hardwareQuality = name == 'quality';
    }
    // 出 HDR 成片用哪个编码器：硬件的 H.265 编得了 10 位就用它，否则 CPU（不让每个任务先失败一次）。
    var hdrEncoder = H264Encoder.x264, hdrQuality = false;
    final hardware = await h264Encoder();
    if (keepHdr && hardware.isHardware && await _works(_hardwareTenBitProbe, hdrEncoderTestArgs(hardware.hevcName))) {
      hdrEncoder = hardware;
      if (Platform.isMacOS && hardware == H264Encoder.videoToolbox) {
        final name = await _hevcQualityProbe!.detect(
          candidates: const ['quality'],
          testArgs: (_) => hardwareQualityTestArgs(hevc: true),
          fallback: '',
        );
        hdrQuality = name == 'quality';
      }
    }
    return (
      encoder: encoder,
      hardwareQuality: hardwareQuality,
      keepHdr: keepHdr,
      hdrEncoder: hdrEncoder,
      hdrQuality: hdrQuality,
      toSdr: toSdr,
    );
  }

  /// 一条视频重新编码的码率依据（见 core 的 [VideoRate]）：[width]、[height]、[fps] 是成片的，其余来自原片的探测结果。
  VideoRate videoRate(
    EncodePlan plan, {
    required int width,
    required int height,
    double? fps,
    int? bitRate,
    String? codec,
    HdrTransfer? hdr,
  }) => VideoRate(
    width: width,
    height: height,
    fps: fps,
    sourceBitRate: bitRate,
    sourceCodec: codec,
    hardwareQuality: hdr != null ? plan.hdrQuality : plan.hardwareQuality,
    hdr: hdr,
  );

  /// 用 VideoToolbox 的画质模式、而且原片码率不高时，在 20%、50%、80% 处各试编 3 秒估一下成片码率
  /// （实测和整条编出来的差 10% 以内，要 1~4 秒）：会超过上限的改成按上限编，成片不会比原片大出一截。
  /// 不用估、估不出来时原样返回 [rate]。放在任务的 `prepare` 里做，见 [FfmpegJob.prepare]。
  Future<VideoRate> sampled(
    VideoRate rate, {
    required String path,
    required double? duration,
    int crf = 23,
    CancelToken? cancel,
  }) async {
    final exec = executor;
    if (exec == null || !rate.worthSampling || duration == null) return rate;
    final points = rateSamplePoints(duration);
    if (points.isEmpty) return rate;
    final dir = Directory(p.join(Directory.systemTemp.path, 'feijian_rate'));
    var bytes = 0, seconds = 0.0;
    try {
      await dir.create(recursive: true);
      if (!_sampleDirSwept) {
        // 上次运行中途退出留下的试编文件，开头清一次（别的窗口正在用的不会超过一小时）。
        _sampleDirSwept = true;
        final old = DateTime.now().subtract(const Duration(hours: 1));
        for (final f in dir.listSync().whereType<File>()) {
          try {
            if (f.lastModifiedSync().isBefore(old)) f.deleteSync();
          } on FileSystemException {
            // 删不掉就留着。
          }
        }
      }
      for (final point in points) {
        if (cancel?.isCancelled ?? false) return rate;
        final out = File(p.join(dir.path, 'sample_${pid}_${++_sampleSerial}.mp4'));
        // 自己的取消信号：用户停止、或 30 秒还没编完（坏文件、慢盘）时结束这个 FFmpeg，不留它在后台跑。
        final stop = CancelToken();
        cancel?.onCancel(stop.cancel);
        final timer = Timer(const Duration(seconds: 30), stop.cancel);
        try {
          final result = await exec.run(
            rateSampleArgs(
              input: path,
              output: out.path,
              seconds: point.seconds,
              duration: point.duration,
              quality: videoToolboxQuality(crf),
              hevc: rate.hevc,
            ),
            cancel: stop,
          );
          if (stop.isCancelled) return rate;
          if (result.ok && out.existsSync()) {
            // 按实际编出来的时长算（靠近片尾、画面比文件晚开始时可能不足 3 秒）；太短的不算数。
            final got = (await exec.probe(out.path)).duration;
            final length = got == null ? 0.0 : got.inMicroseconds / 1e6;
            if (length >= 1) {
              bytes += out.lengthSync();
              seconds += length;
            }
          }
        } finally {
          timer.cancel();
          if (out.existsSync()) out.deleteSync();
        }
      }
    } on Exception {
      // 估不出来（读不了、超时）就不估：按画质编，不封顶。
      return rate;
    }
    return seconds <= 0 || bytes <= 0 ? rate : rate.withSample((bytes * 8 / seconds).round());
  }

  /// 测试用：注入任意执行器。
  @visibleForTesting
  factory EngineService.withExecutor(MediaExecutor executor, {int concurrency = 2}) =>
      EngineService._(executor, JobQueue(executor, concurrency: concurrency), 'test', null);

  /// 后台先把 ffprobe 和系统的 sips 各跑一次：第一次启动它们要多花零点几秒到一两秒（加载、系统检查），
  /// 放在打开 App 时做，第一次拖文件进来就不用等（2026-12-12 实测：冷启动读一张图 0.35 秒，之后 0.02 秒）。
  static void _warmUp(String ffprobe) {
    unawaited(Process.run(ffprobe, ['-hide_banner', '-version']).then((_) {}, onError: (_) {}));
    if (Platform.isMacOS) unawaited(Process.run('/usr/bin/sips', ['--help']).then((_) {}, onError: (_) {}));
  }

  static Future<EngineService> create() async {
    if (Platform.isIOS || Platform.isAndroid) {
      // 移动端不能起子进程。接入 FFmpeg 库（ffmpeg_kit_flutter_new 或自编译）后，
      // 在这里换成对应的 MediaExecutor 实现，界面和 core 不用改。
      return EngineService._(null, null, null, '移动端执行层尚未接入');
    }
    final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
    final version = await executor.version();
    if (version == null) {
      return EngineService._(executor, null, null, '找不到可用的 ffmpeg（${executor.description}）');
    }
    _warmUp(executor.binaries.ffprobe);
    // 分割会一次排入很多小片段，3 路并发与 4.0（单视频 2~4 路）大致相当。
    return EngineService._(executor, JobQueue(executor, concurrency: 3), version, null);
  }
}

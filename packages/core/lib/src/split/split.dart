import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../video_rate.dart';

/// 分割：按时长随机分段、按镜头分段、随机变速。规则沿用 4.0 的 `split_tab.py`。

/// 分割模块认的视频格式（只看文件夹第一层）。4.0 的 9 种之外，5.0 补上 m4v、webm 和 ts 系列。
const Set<String> splitVideoExtensions = {
  '.mp4', '.m4v', '.mov', '.mkv', '.avi', '.3gp', '.flv', '.wmv', '.mpeg', '.mpg', //
  '.webm', '.ts', '.mts', '.m2ts',
};

bool isSplitVideo(String path) => splitVideoExtensions.contains(p.extension(path).toLowerCase());

enum SplitMode {
  duration('按时长分割', '非丨按时长分割', 'part'),
  shot('按镜头分割', '非丨按镜头分割', 'shot');

  const SplitMode(this.label, this.folderPrefix, this.partWord);

  final String label;

  /// 导出目录前缀，例如 `非丨按时长分割_20261129183005`。
  final String folderPrefix;

  /// 片段文件名里的词：`采访_part3.mp4`、`采访_shot3.mp4`。
  final String partWord;
}

/// 一个片段，单位秒。
class Segment {
  const Segment(this.start, this.end);

  final double start;
  final double end;

  double get duration => end - start;

  @override
  bool operator ==(Object other) => other is Segment && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'Segment(${start.toStringAsFixed(3)}–${end.toStringAsFixed(3)})';
}

/// 导出目录名：`非丨按时长分割_20261129183005`（与 4.0 相同，日期和时间之间没有下划线）。
String splitFolderName(SplitMode mode, DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${mode.folderPrefix}_${now.year}${two(now.month)}${two(now.day)}'
      '${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

// ---------------------------------------------------------------------------
// 按时长分割
// ---------------------------------------------------------------------------

/// 把 [total] 秒随机切成若干段，每段在 [min]~[max] 之间，总长不变。
///
/// 和 4.0 的 `split_single_video` 一样逐段独立随机，但 4.0 在剩余不足时对半分或并进上一段，
/// 常切出明显超过 [max] 的段（例如 12 秒、4~5 秒，可能切成 4.2 + 7.8，而 4+4+4 完全可行）。5.0 的规则：
///
/// 1. 剩余不超过 [max] 时作为最后一段；
/// 2. 否则在 [min, max] 里随机取一段，但只取“剩下的部分还能整分成若干段、每段都在区间内”的值，
///    所以最后一段也一定在区间内；
/// 3. 总长本身无法整分时（例如 11 秒、6~10 秒）均分，选超出区间最少的段数；
/// 4. 视频比 [min] 还短时返回空列表（不切）。
List<double> randomDurations(double total, double min, double max, math.Random rng) {
  if (min <= 0 || max <= 0 || min > max) {
    throw ArgumentError('时长区间无效：$min ~ $max');
  }
  const eps = 1e-9;
  if (total + eps < min) return const [];
  bool splittable(double x) => x.abs() < eps || (x / max - eps).ceil() <= (x / min + eps).floor();
  if (!splittable(total)) {
    // 无解：均分。段数少 → 每段略长于 max；段数多 → 每段略短于 min。取偏差小的。
    final longer = math.max(1, (total / min + eps).floor()), shorter = (total / max - eps).ceil();
    final overBy = total / longer - max, underBy = min - total / shorter;
    final n = overBy <= underBy ? longer : shorter;
    return List.filled(n, total / n);
  }
  final durations = <double>[];
  var remaining = total;
  while (remaining > max + eps) {
    double? pick;
    for (var i = 0; i < 64 && pick == null; i++) {
      final d = min + rng.nextDouble() * (max - min);
      if (splittable(remaining - d)) pick = d;
    }
    // 可选范围很窄时（接近结尾）随机多次也可能碰不到：按 1 毫秒的格子把可选值找全再挑。
    pick ??= () {
      final ok = [
        for (var d = min; d <= max + eps; d += 0.001)
          if (splittable(remaining - d)) d,
      ];
      return ok.isEmpty ? remaining / (remaining / max).ceil() : ok[rng.nextInt(ok.length)];
    }();
    durations.add(pick);
    remaining -= pick;
  }
  durations.add(remaining);
  return durations;
}

/// 连续时长 → 片段。
List<Segment> segmentsFromDurations(List<double> durations) {
  final segments = <Segment>[];
  var start = 0.0;
  for (final d in durations) {
    segments.add(Segment(start, start + d));
    start += d;
  }
  return segments;
}

// ---------------------------------------------------------------------------
// 按镜头分割
// ---------------------------------------------------------------------------

/// 旧版检测（FFmpeg `select='gt(scene,X)'`）的阈值。5.0 默认用 [ShotDetector]，
/// 只有执行器不能逐帧输出画面时才退回这种方式。
const double kShotSceneThreshold = 0.3;

/// 旧版检测的 FFmpeg 参数：只解码视频，把超过阈值的帧时间打印到日志。
List<String> sceneDetectArgs(String input, {double threshold = kShotSceneThreshold}) => [
  '-i',
  input,
  '-an',
  '-sn',
  '-dn',
  '-vf',
  "select='gt(scene,${threshold.toStringAsFixed(3)})',metadata=print",
  '-f',
  'null',
  '-',
];

final RegExp _ptsTime = RegExp(r'pts_time:\s*([0-9]+(?:\.[0-9]+)?)');

/// 从 `metadata=print` 的日志里取出镜头切换时间（秒），升序去重。
List<double> parseSceneTimes(Iterable<String> logLines) {
  final times = <double>{};
  for (final line in logLines) {
    if (!line.contains('Parsed_metadata')) continue;
    final match = _ptsTime.firstMatch(line);
    if (match != null) times.add(double.parse(match.group(1)!));
  }
  return times.toList()..sort();
}

/// 镜头切换点之间至少隔多少秒，更近的切点合并（4.0 的 `merge_close_scenes`）。
const double kShotMinGap = 1.5;

/// 镜头切换点 → 片段：
///
/// 1. 补上开头 0 和结尾；
/// 2. 合并间隔小于 [kShotMinGap] 的切换点（4.0 的规则）；
/// 3. 最后一个切点离结尾不足 [kShotMinGap] 时去掉，片尾并入上一段。4.0 会直接丢掉不超过 1 秒的片尾，
///    导致成品少了结尾；5.0 保证所有片段首尾相接、覆盖整段视频。
///
/// 没检测到任何切换点时返回空列表，由调用方决定（按固定间隔 [smartIntervals] 切，4.0 的兜底）。
/// 视频不超过 1 秒时也返回空列表。
///
/// 与 4.0 的差异：4.0 超过 10 分钟不检测、最多取 50 个切点（PySceneDetect 吃内存），
/// 5.0 流式检测不受时长限制，这两条都去掉了。
List<Segment> shotSegments({required List<double> sceneTimes, required double duration}) {
  if (duration <= 1.0) return const [];
  final cuts = sceneTimes.where((t) => t > 0 && t < duration).toList()..sort();
  if (cuts.isEmpty) return const [];
  return _segmentsFrom(_keepSpaced([0.0, ...cuts, duration], kShotMinGap));
}

/// 没检测到镜头切换时的兜底：4.0 的 `generate_smart_intervals`，按视频长短选固定间隔。
List<Segment> intervalSegments(double duration) {
  if (duration <= 1.0) return const [];
  return _segmentsFrom(smartIntervals(duration));
}

List<Segment> _segmentsFrom(List<double> points) => [
  for (var i = 0; i < points.length - 1; i++) Segment(points[i], points[i + 1]),
];

/// 保留首尾，中间点与上一个保留点间隔不足 [minGap] 则丢弃；最后一个中间点离结尾不足 [minGap] 时也丢弃。
List<double> _keepSpaced(List<double> points, double minGap) {
  if (points.length <= 2) return points;
  final kept = [points.first];
  for (var i = 1; i < points.length - 1; i++) {
    if (points[i] - kept.last >= minGap) kept.add(points[i]);
  }
  if (kept.length > 1 && points.last - kept.last < minGap) kept.removeLast();
  kept.add(points.last);
  return kept;
}

/// 4.0 的 `generate_smart_intervals`：按视频长短选固定间隔。片尾不足半个间隔时并入上一段（4.0 会丢掉不超过 1 秒的片尾）。
List<double> smartIntervals(double duration) {
  final interval = switch (duration) {
    <= 30 => 5.0,
    <= 60 => 10.0,
    <= 180 => 15.0,
    <= 600 => 20.0,
    _ => 30.0,
  };
  final points = [0.0];
  for (var t = interval; t < duration; t += interval) {
    points.add(t);
  }
  if (points.length > 1 && duration - points.last < interval / 2) points.removeLast();
  points.add(duration);
  return points;
}

// ---------------------------------------------------------------------------
// 随机变速与剪切命令
// ---------------------------------------------------------------------------

const double kRandomSpeedMin = 0.95;
const double kRandomSpeedMax = 1.05;

/// 0.95x~1.05x 之间随机取速度，保留 4 位小数；未开启时为 1。
double randomSpeed(bool enabled, math.Random rng) {
  if (!enabled) return 1.0;
  final v = kRandomSpeedMin + rng.nextDouble() * (kRandomSpeedMax - kRandomSpeedMin);
  return double.parse(v.toStringAsFixed(4));
}

/// H.264 编码器。桌面端会先探测可用的硬件编码器，失败时退回 [x264]。
enum H264Encoder {
  nvenc('h264_nvenc', 'NVIDIA GPU', 'hevc_nvenc'),
  amf('h264_amf', 'AMD GPU', 'hevc_amf'),
  qsv('h264_qsv', 'Intel GPU', 'hevc_qsv'),
  videoToolbox('h264_videotoolbox', 'Apple 硬件编码', 'hevc_videotoolbox'),
  x264('libx264', 'CPU', 'libx265');

  const H264Encoder(this.ffmpegName, this.label, this.hevcName);

  final String ffmpegName;

  /// 同一种硬件（或 CPU）的 H.265 编码器。
  final String hevcName;
  final String label;

  bool get isHardware => this != x264;
}

/// 按平台排列的硬件编码器候选，顺序与 4.0 相同：NVIDIA > AMD > Intel。
List<H264Encoder> hardwareEncoderCandidates({required bool isWindows, required bool isMacOS}) {
  if (isMacOS) return const [H264Encoder.videoToolbox];
  if (isWindows) return const [H264Encoder.nvenc, H264Encoder.amf, H264Encoder.qsv];
  return const [];
}

/// 测试某个编码器能否真正工作的参数（编码 1 秒空画面）。
List<String> encoderTestArgs(H264Encoder encoder, {bool hevc = false}) => [
  '-f',
  'lavfi',
  '-i',
  'nullsrc=s=256x256:d=1',
  '-c:v',
  hevc ? encoder.hevcName : encoder.ffmpegName,
  '-f',
  'null',
  '-',
];

/// H.264 编码参数，各功能共用。
///
/// 给了 [rate] 时按“封顶的恒定画质”来（见 [VideoRate]）：
/// * CPU：CRF [crf]（分割 23、水印 20、混剪 18，沿用 4.0），再加码率上限；
/// * VideoToolbox 且支持画质模式：`-q:v`；试编估出来会超上限时改成按上限的码率编；
/// * 其他硬件编码器：按画面大小给码率，不超过上限。
///
/// 不给 [rate] 时沿用 4.0 的固定码率：5M，峰值 8M。VideoToolbox 不认 -preset。
///
/// [rate] 要求 H.265 时（[VideoRate.hevc]）换成对应的 H.265 编码器，规则不变；加 `hvc1` 标记，苹果的播放器才认。
/// [rate] 要求保留 HDR 时（[VideoRate.hdr]）再加 10 位和色彩标记；像素格式由调用方按 [VideoRate.pixelFormat] 给。
List<String> h264EncodeArgs(H264Encoder encoder, {int crf = 23, VideoRate? rate}) {
  final cap = rate?.cap;
  final hevc = rate?.hevc ?? false;
  final hdr = rate?.hdr;
  final tag = [
    if (hevc) ...['-tag:v', 'hvc1'],
    // 保留 HDR：10 位，色彩标记照原样写上（不写的话播放器当普通画面放，发灰）。
    if (hdr != null) ...[
      if (encoder != H264Encoder.x264) ...['-profile:v', 'main10'],
      '-color_primaries',
      'bt2020',
      '-color_trc',
      hdr.ffmpegName,
      '-colorspace',
      'bt2020nc',
    ],
  ];
  if (encoder == H264Encoder.x264) {
    return [
      '-c:v',
      hevc ? 'libx265' : 'libx264',
      '-preset',
      'veryfast',
      '-crf',
      // x265 的 CRF 比 x264 大 2 时画质相当（实测差 0.3 分以内），码率少一半上下。
      '${hevc ? crf + 2 : crf}',
      if (cap != null) ...['-maxrate', '$cap', '-bufsize', '${cap * 2}'],
      // x265 自己往终端打一堆信息，会被当成报错的最后一行；线程池和 x264 一样限 4 个（同时跑 3 个任务，不把机器占满）。
      ...(hevc ? const ['-x265-params', 'log-level=error:pools=4'] : const ['-threads', '4']),
      ...tag,
    ];
  }
  final name = hevc ? encoder.hevcName : encoder.ffmpegName;
  if (encoder == H264Encoder.videoToolbox && rate != null && rate.hardwareQuality && !rate.overCap) {
    return ['-c:v', name, '-q:v', '${videoToolboxQuality(crf)}', ...tag];
  }
  // 试编超了上限的，直接按上限编；其他的按画面大小给（同样不超过上限）。
  final target = rate == null ? null : (rate.overCap ? rate.cap! : rate.target);
  final bitrate = target == null
      ? const ['-b:v', '5M', '-maxrate', '8M', '-bufsize', '10M']
      : ['-b:v', '$target', '-maxrate', '${target * 8 ~/ 5}', '-bufsize', '${target * 2}'];
  return [
    '-c:v',
    name,
    // 各家的“速度 / 画质”档位写法不一样：AMF 没有 -preset medium（新版 FFmpeg 会直接报错），用它自己的 -quality。
    ...switch (encoder) {
      H264Encoder.videoToolbox => const <String>[],
      H264Encoder.amf => const ['-quality', 'balanced'],
      H264Encoder.nvenc => const ['-preset', 'fast'],
      _ => const ['-preset', 'medium'],
    },
    ...bitrate,
    ...tag,
  ];
}

/// 片段在原片里的起止帧：`[first, end)`。切点按 [fps] 四舍五入到最近的帧边界。
(int, int) segmentFrames(Segment segment, double fps) {
  final first = (segment.start * fps).round();
  final end = math.max(first + 1, (segment.end * fps).round());
  return (first, end);
}

/// 重新编码时先跳到切点前这么多秒再解码，见 [subclipArgs]。
const double kSeekPreroll = 3.0;

/// 剪出一段（可变速），规则沿用 4.0 的 `build_subclip_command`（编码参数、变速滤镜），切法改为按帧精确截取。
///
/// 返回不含 `ffmpeg` 本身的参数；进度参数由执行层追加。
///
/// 4.0 用 `-ss 起点 -t 时长` 让 FFmpeg 跳转并截取，实测有三类误差：
/// * 随机秒数四舍五入后，相邻两段的交界有时落在同一帧上（13 段里 5 处重复 1 帧）；
/// * 开放 GOP 的视频（手机 HEVC 常见），起点紧挨在关键帧前时 FFmpeg 跳到下一个关键帧，丢 2~3 帧；
/// * 画面不是从 0 秒开始的文件（有的 WMV 从 0.046 秒开始），每段都早一帧。
///
/// 5.0 的做法：先跳到切点前 [kSeekPreroll] 秒（粗跳，落在更早的关键帧上，开放 GOP 也能完整解码），
/// 再用 `trim` 按每帧的真实时间截取：给了 [fps] 时首尾各留半帧余量，每段正好是 [segmentFrames] 那些帧；
/// [startOffset] 是画面比文件起点晚开始的秒数。声音用 `atrim` 截同一段时间，音画对齐。
List<String> subclipArgs({
  required String input,
  required Segment segment,
  required String output,
  required H264Encoder encoder,
  double speed = 1.0,
  bool hasAudio = true,
  double? fps,
  double startOffset = 0,
  VideoRate? rate,
  HdrTransfer? toSdr,
}) {
  // 以“画面起点”为 0 的时间：片段第一帧和结束帧（不含）。
  double vStart, vEnd, margin;
  if (fps != null && fps > 0) {
    final (first, end) = segmentFrames(segment, fps);
    vStart = first / fps;
    vEnd = end / fps;
    margin = 0.5 / fps;
  } else {
    vStart = segment.start;
    vEnd = segment.end;
    margin = 0;
  }
  // 粗跳的位置（相对文件起点，FFmpeg 的 -ss 就是这个时间轴）；跳转后时间轴以这里为 0。
  final pre = math.max(0.0, startOffset + vStart - kSeekPreroll);
  double at(double v) => math.max(0.0, startOffset + v - pre);
  final from = vStart == 0 ? 0.0 : at(vStart - margin), to = at(vEnd - margin);
  final aFrom = at(vStart), aTo = at(vEnd);

  final videoArgs = h264EncodeArgs(encoder, rate: rate);
  // 硬件编码器普遍不接受 10bit / 4:4:4 输入，统一成 yuv420p，和 4.0 的 libx264 输出一致；保留 HDR 时是 10 位。
  final pixFmt = ['-pix_fmt', rate?.pixelFormat ?? 'yuv420p'];
  final keepHdr = rate?.hdr;
  // yuv420p 要求宽高都是偶数：奇数尺寸（裁剪过的录屏等）裁掉最后 1 像素，否则所有编码器都会失败。
  const even = 'crop=trunc(iw/2)*2:trunc(ih/2)*2';
  final s = double.parse(speed.toStringAsFixed(4));
  final changeSpeed = (s - 1.0).abs() >= 0.0001;
  final sp = s.toStringAsFixed(4);

  final video =
      // [toSdr]：原片是 HDR 而这台机器出不了 HDR 成片时，转成普通画面（见 [hdrToSdrFilter]）。
      '[0:v]trim=start=${_fmt6(from)}:end=${_fmt6(to)},setpts=PTS-STARTPTS,${toSdr != null ? '${hdrToSdrFilter(toSdr)},' : ''}${keepHdr != null ? '${hdrTagFilter(keepHdr)},' : ''}$even'
      '${changeSpeed ? ',setpts=PTS/$sp' : ''}[v]';
  final audio =
      '[0:a]atrim=start=${_fmt6(aFrom)}:end=${_fmt6(aTo)},asetpts=PTS-STARTPTS'
      '${changeSpeed ? ',atempo=$sp' : ''}[a]';
  return [
    '-y',
    '-loglevel',
    'error',
    if (pre > 0) ...['-ss', _fmt6(pre)],
    // 只读到片段结束后 1 秒，不解码到文件末尾。
    '-t',
    _fmt6(to + 1),
    '-i',
    input,
    '-filter_complex',
    hasAudio ? '$video;$audio' : video,
    '-map',
    '[v]',
    if (hasAudio) ...['-map', '[a]'],
    ...videoArgs,
    ...pixFmt,
    ...(hasAudio ? ['-c:a', 'aac', '-b:a', '128k'] : ['-an']),
    '-movflags',
    '+faststart',
    output,
  ];
}

String _fmt6(double v) => v.toStringAsFixed(6).replaceFirst(RegExp(r'\.?0+$'), '');

/// 片段文件名（不含扩展名）：`采访_part3`、`采访_shot3`。
String segmentBaseName(String input, SplitMode mode, int index) =>
    '${p.basenameWithoutExtension(input)}_${mode.partWord}$index';

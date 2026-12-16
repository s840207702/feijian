import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../sorting.dart';
import '../video_rate.dart';
import '../split/split.dart' show H264Encoder, h264EncodeArgs, kSeekPreroll, splitVideoExtensions;

/// 混剪：把素材目录里的视频首尾相接地切成若干条固定时长的成片。规则沿用 4.0 的 `montage_tab.py`。

/// 混剪认的视频格式：与分割相同（4.0 的 9 种之外补上 m4v、webm 和 ts 系列）。
const Set<String> montageVideoExtensions = splitVideoExtensions;

bool isMontageVideo(String path) => montageVideoExtensions.contains(p.extension(path).toLowerCase());

/// 单条成片最短时长（秒）。再短没有意义，填 0.000001 这种值还会规划出上亿条、卡住界面。
const double kMontageMinTarget = 1.0;

enum MontageOrder {
  sequence('顺序'),
  random('乱序');

  const MontageOrder(this.label);
  final String label;
}

/// 一个素材视频及其探测信息。
class MontageClip {
  const MontageClip({
    required this.path,
    required this.relativePath,
    required this.duration,
    this.width,
    this.height,
    this.hasAudio = true,
    this.startOffset = 0,
    this.bitRate,
    this.codec,
    this.hdr,
  });

  /// HDR 素材：混剪的成片是普通画面，用到它时先转换。
  final HdrTransfer? hdr;

  /// 画面的码率和编码名：成片的码率上限按用到的素材里最高的来，见 [montageRate]。
  final int? bitRate;
  final String? codec;

  final String path;

  /// 相对素材目录的路径，用于排序，例如 `A/clip2.mp4`。
  final String relativePath;

  /// 可用的画面时长（秒）：取视频流本身的时长，音轨比画面长时不算多出来的部分。
  final double duration;

  /// 实际显示的宽高（已按旋转转正、按像素宽高比还原）。
  final int? width;
  final int? height;
  final bool hasAudio;

  /// 画面比文件起点晚开始的秒数（例如某些 WMV 为 0.046）。
  final double startOffset;
}

/// 成片里的一段：从 [input] 的 [start] 秒开始取 [duration] 秒（以画面起点为 0）。
/// 混剪成片的码率依据：尺寸是成片的，上限取素材里最高的那个（画面来自好几个素材，按最清楚的那个留余量）。
/// 有素材读不到码率时不封顶。
///
/// 注意：Apple 芯片上 VideoToolbox 按画质编码时自己封不了顶，混剪又没有“一条原片”可以先试编，
/// 所以那里这个上限不起作用（实测按画质编出来的不超过相机素材本身）；CPU 和其他硬件编码器上起作用。
VideoRate montageRate(
  Iterable<MontageClip> clips, {
  required int width,
  required int height,
  double fps = 30,
  bool hardwareQuality = false,
  bool hevc = false,
}) {
  MontageClip? best;
  int? bestCap;
  for (final c in clips) {
    final cap = VideoRate(width: width, height: height, fps: fps, sourceBitRate: c.bitRate, sourceCodec: c.codec).cap;
    if (cap == null) {
      best = null;
      break;
    }
    if (bestCap == null || cap > bestCap) (best, bestCap) = (c, cap);
  }
  return VideoRate(
    width: width,
    height: height,
    fps: fps,
    sourceBitRate: best?.bitRate,
    sourceCodec: best?.codec,
    hardwareQuality: hardwareQuality,
    hevc: hevc,
  );
}

class MontagePiece {
  const MontagePiece({
    required this.input,
    required this.start,
    required this.duration,
    this.hasAudio = true,
    this.startOffset = 0,
    this.width,
    this.height,
  });

  final String input;
  final double start;
  final double duration;
  final bool hasAudio;
  final double startOffset;

  /// 素材实际显示的宽高；知道了才能判断要不要垫模糊背景。
  final int? width;
  final int? height;

  int get _startUs => (start * 1e6).round();
  int get _durationUs => (duration * 1e6).round();

  @override
  bool operator ==(Object other) =>
      other is MontagePiece &&
      other.input == input &&
      other._startUs == _startUs &&
      other._durationUs == _durationUs &&
      other.hasAudio == hasAudio;

  @override
  int get hashCode => Object.hash(input, _startUs, _durationUs, hasAudio);

  @override
  String toString() => 'Piece(${p.basename(input)} ${start.toStringAsFixed(3)}+${duration.toStringAsFixed(3)})';
}

/// 4.0 的 `collect_montage_video_files`：素材目录第一层和一级子目录里的视频，按相对路径自然排序。
/// [relativePaths] 由调用方从文件系统读出（相对素材目录）；这里只做筛选和排序。
List<String> selectMontageFiles(Iterable<String> relativePaths) {
  final picked = relativePaths.where((rel) {
    final parts = p.split(rel);
    if (parts.length > 2) return false; // 只到一级子目录
    if (parts.any((x) => x.startsWith('.'))) return false;
    return isMontageVideo(rel);
  }).toList();
  picked.sort((a, b) => naturalCompare(_slash(a), _slash(b)));
  return picked;
}

String _slash(String path) => path.replaceAll(r'\', '/');

int _us(double seconds) => (seconds * 1e6).round();

/// 可合成数量：总时长 ÷ 单条时长，向下取整（4.0 的“可合成数量”）。按微秒整数计算，不受浮点误差影响。
int montageCount(double totalSeconds, double targetSeconds) {
  if (!targetSeconds.isFinite || !totalSeconds.isFinite || targetSeconds <= 0 || totalSeconds <= 0) return 0;
  return _us(totalSeconds) ~/ _us(targetSeconds);
}

/// 规划每条成片由哪些素材片段组成，规则沿用 4.0 `MontageTask.run`：
///
/// * 顺序模式按相对路径自然排序，乱序模式打乱素材文件顺序（每条成片仍是依次往后取）；
/// * 从第一个素材开始连续往后取，一条成片取满 [target] 秒就开始下一条，素材剩余部分接着用；
/// * 成片条数 = 总时长 ÷ 单条时长向下取整，不足一条的零头不用。
///
/// 与 4.0 的差异：4.0 用 0.01 秒容差，素材剩余不足 0.01 秒就扔掉，许多素材累计下来会少出成片
/// （例如 200 个 1.008 秒的素材、每条 1 秒，显示 201 条、实际 200 条）；5.0 按微秒整数推进，一点不丢。
List<List<MontagePiece>> planMontage(
  List<MontageClip> clips,
  double target, {
  MontageOrder order = MontageOrder.random,
  math.Random? random,
}) {
  final total = clips.fold<double>(0, (sum, c) => sum + c.duration);
  final count = montageCount(total, target);
  if (count == 0) return const [];

  final ordered = [...clips]..sort((a, b) => naturalCompare(_slash(a.relativePath), _slash(b.relativePath)));
  if (order == MontageOrder.random) ordered.shuffle(random ?? math.Random());

  final targetUs = _us(target);
  final result = <List<MontagePiece>>[];
  var index = 0;
  var positionUs = 0;
  for (var n = 0; n < count; n++) {
    final pieces = <MontagePiece>[];
    var remaining = targetUs;
    while (remaining > 0 && index < ordered.length) {
      final clip = ordered[index];
      final available = _us(clip.duration) - positionUs;
      if (available <= 0) {
        index++;
        positionUs = 0;
        continue;
      }
      final use = math.min(available, remaining);
      pieces.add(
        MontagePiece(
          input: clip.path,
          start: positionUs / 1e6,
          duration: use / 1e6,
          hasAudio: clip.hasAudio,
          startOffset: clip.startOffset,
          width: clip.width,
          height: clip.height,
        ),
      );
      positionUs += use;
      remaining -= use;
    }
    if (pieces.isNotEmpty) result.add(pieces);
  }
  return result;
}

/// 成片分辨率：素材里总时长最长的那种尺寸（并列时取排序靠前的那个），宽高取偶数；都未知时用竖屏 1080×1920。
///
/// 按时长而不是按文件数，避免几个短的竖屏片段把以横屏为主的素材带成竖屏。
/// 4.0 直接把各片段流复制拼接，素材尺寸不一致时成片会花屏或无法播放；5.0 统一缩放加黑边到这个尺寸。
/// 尺寸用实际显示的宽高（手机竖拍以横屏编码 + 旋转保存时算竖屏）。
(int, int) montageResolution(List<MontageClip> clips) {
  final sorted = [...clips]..sort((a, b) => naturalCompare(_slash(a.relativePath), _slash(b.relativePath)));
  final seconds = <(int, int), double>{};
  final firstSeen = <(int, int)>[];
  for (final c in sorted) {
    final w = c.width, h = c.height;
    if (w == null || h == null || w <= 0 || h <= 0) continue;
    final key = (math.max(2, w - w % 2), math.max(2, h - h % 2));
    if (!seconds.containsKey(key)) firstSeen.add(key);
    seconds[key] = (seconds[key] ?? 0) + c.duration;
  }
  if (seconds.isEmpty) return (1080, 1920);
  var best = firstSeen.first;
  for (final k in firstSeen) {
    if (seconds[k]! > seconds[best]! + 1e-9) best = k;
  }
  return best;
}

/// 混剪输出目录名：`合成结果_20261129183005`（与 4.0 相同）。
String montageFolderName(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '合成结果_${now.year}${two(now.month)}${two(now.day)}${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 第 [n] 条成片的文件名：`montage_1.mp4`（与 4.0 相同）。
String montageFileName(int n) => 'montage_$n.mp4';

/// 截取画面时起点往前多带的秒数（大于低帧率素材的一帧间隔）。
const double _leadIn = 0.25;

String _fmt6(double v) => v.toStringAsFixed(6).replaceFirst(RegExp(r'\.?0+$'), '');

/// 素材比例和成片差多少才垫模糊背景（差一两个像素的不算）。
const double _aspectTolerance = 0.01;

/// 把一段画面放进 [width]×[height]：比例一样直接缩放；不一样时加黑边，[blurFill] 时改垫模糊背景。
///
/// 模糊背景：同一画面放大到铺满、裁掉多出来的部分、模糊并压暗，原画面居中叠在上面。
/// 背景先缩到四分之一再模糊（快得多，模糊之后看不出差别）。
String _fit(int index, MontagePiece piece, int width, int height, bool blurFill) {
  final w = piece.width, h = piece.height;
  final known = w != null && h != null && w > 0 && h > 0;
  if (known && (w / h - width / height).abs() < _aspectTolerance) return 'scale=$width:$height';
  // 前景缩到放得下的最大尺寸：知道素材尺寸就直接算（偶数、每边至少 2，极窄的画面不会缩成 0）；
  // 不知道时交给 FFmpeg 按比例算。
  final String contain;
  if (known) {
    final k = math.min(width / w, height / h);
    int even(double v, int limit) => math.min(limit, math.max(2, (v / 2).round() * 2));
    contain = 'scale=${even(w * k, width)}:${even(h * k, height)}';
  } else {
    contain = 'scale=$width:$height:force_original_aspect_ratio=decrease:force_divisible_by=2';
  }
  if (!blurFill) return '$contain,pad=$width:$height:(ow-iw)/2:(oh-ih)/2:color=black';
  final bw = math.max(2, (width ~/ 8) * 2), bh = math.max(2, (height ~/ 8) * 2);
  return 'split[fg$index][bg$index];'
      '[bg$index]scale=$bw:$bh:force_original_aspect_ratio=increase,crop=$bw:$bh,gblur=sigma=6,'
      'eq=brightness=-0.06,scale=$width:$height[bgb$index];'
      '[fg$index]$contain[fgs$index];'
      '[bgb$index][fgs$index]overlay=(W-w)/2:(H-h)/2';
}

/// 一条成片的 FFmpeg 参数：一次命令完成截取、统一尺寸和帧率（30fps，与 4.0 相同）、拼接。
///
/// 截取沿用分割的做法（见 [subclipArgs]）：每段先跳到起点前 [kSeekPreroll] 秒再解码，用 `trim`/`atrim`
/// 按真实时间截取，开放 GOP 的 HEVC 不丢帧、画面晚开始的 WMV 不错位。
///
/// 每段的帧数和采样数按整条成片的累计时间分配：第 i 段占输出的 `[round(T_i×30), round(T_{i+1}×30))` 帧，
/// 采样同理，所以整条正好 `单条时长×30` 帧、`单条时长×44100` 个采样。4.0 / 5.0 早期每段各自转 30fps
/// 再拼接，取整误差会累积（实测目标 3 秒的成片出来 3.33 秒）。
///
/// 给了 [rate] 时按“封顶的恒定画质”编码（见 [montageRate]），否则沿用固定码率。
///
/// 声音按原素材里的真实时间对齐：音轨比画面晚开始的素材在开头补静音（以前各自归零，声音会提前）。
/// 没有音轨的素材补静音；[mute] 时整条不带音频（4.0 的“静音导出”）。
List<String> montageArgs({
  required List<MontagePiece> pieces,
  required String output,
  required int width,
  required int height,
  required H264Encoder encoder,
  VideoRate? rate,
  Map<String, HdrTransfer> hdrInputs = const {},
  bool mute = false,
  bool blurFill = false,
  int fps = 30,
  int sampleRate = 44100,
}) {
  if (pieces.isEmpty) throw ArgumentError('成片没有任何片段');
  final inputs = <String>[];
  final filters = <String>[];
  final videoLabels = StringBuffer(), audioLabels = StringBuffer();
  var videoCount = 0;
  var elapsedUs = 0;
  for (final (i, piece) in pieces.indexed) {
    final startUs = elapsedUs, endUs = elapsedUs + _us(piece.duration);
    elapsedUs = endUs;
    final frames = (endUs * fps / 1e6).round() - (startUs * fps / 1e6).round();
    final samples = (endUs * sampleRate / 1e6).round() - (startUs * sampleRate / 1e6).round();

    // 粗跳位置（文件时间轴）；跳转后的时间轴以它为 0。
    final pre = math.max(0.0, piece.startOffset + piece.start - kSeekPreroll);
    final from = math.max(0.0, piece.startOffset + piece.start - pre);
    final to = from + piece.duration;
    inputs.addAll([
      if (pre > 0) ...['-ss', _fmt6(pre)],
      '-t',
      _fmt6(to + 1),
      '-i',
      piece.input,
    ]);

    if (frames > 0) {
      filters.add(
        // 起点往前多带 [_leadIn] 秒、时间轴以真正的起点为 0：fps 会用起点前最近的一帧补第 0 帧。
        // 否则只取一小截（例如 25fps 素材的最后 0.023 秒）时这一截里可能一帧都没有，整条少 1 帧。
        '[$i:v]trim=start=${_fmt6(math.max(0, from - _leadIn))}:end=${_fmt6(to)},setpts=PTS-${_fmt6(from)}/TB,'
        // 先定帧率和像素格式，再缩放、垫背景：高帧率素材不白算多余的帧，10-bit 素材前后景格式一致。
        // HDR 素材（[hdrInputs]）先定帧率、缩到成片大小，再转成普通画面：成片是普通画面，不转的话这几段发灰。
        '${hdrInputs[piece.input] == null ? '' : 'fps=$fps:start_time=0,${hdrShrinkFilter(width, height)},${hdrToSdrFilter(hdrInputs[piece.input]!)},'}'
        'scale=trunc(iw*sar/2)*2:ih,setsar=1,fps=$fps:start_time=0,format=yuv420p,'
        '${_fit(i, piece, width, height, blurFill)},setsar=1,'
        'tpad=stop_mode=clone:stop_duration=2,trim=end_frame=$frames,setpts=PTS-STARTPTS[v$i]',
      );
      videoLabels.write('[v$i]');
      videoCount++;
    }
    if (!mute) {
      filters.add(
        piece.hasAudio
            ? '[$i:a]atrim=start=${_fmt6(from)}:end=${_fmt6(to)},asetpts=PTS-${_fmt6(from)}/TB,'
                  'aresample=async=1:first_pts=0,aformat=sample_rates=$sampleRate:channel_layouts=stereo,'
                  'apad,atrim=end_sample=$samples,asetpts=PTS-STARTPTS[a$i]'
            : 'anullsrc=channel_layout=stereo:sample_rate=$sampleRate,atrim=end_sample=$samples[a$i]',
      );
      audioLabels.write('[a$i]');
    }
  }
  filters.add('${videoLabels}concat=n=$videoCount:v=1:a=0[v]');
  if (!mute) filters.add('${audioLabels}concat=n=${pieces.length}:v=0:a=1[a]');

  return [
    '-y',
    '-loglevel',
    'error',
    ...inputs,
    '-filter_complex',
    filters.join(';'),
    '-map',
    '[v]',
    if (!mute) ...['-map', '[a]'],
    ...h264EncodeArgs(encoder, crf: 18, rate: rate),
    '-pix_fmt',
    'yuv420p',
    if (mute) '-an' else ...['-c:a', 'aac', '-b:a', '128k'],
    '-movflags',
    '+faststart',
    output,
  ];
}

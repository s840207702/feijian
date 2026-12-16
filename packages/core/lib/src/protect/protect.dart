import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../video_rate.dart';
import 'phone_spec.dart';

/// 加壳：图片/视频套手机壳，支持单个、批量、拼贴。尺寸、圆角、命名、透明视频参数沿用 4.0 的 `protect_tab.py`。
///
/// 4.0 用 Pillow/OpenCV 逐帧合成再编码；5.0 全部用 FFmpeg 滤镜一次完成：
/// 画面按“铺满裁切”缩放到屏幕区域 → 圆角蒙版（alphamerge）→ 放到透明画布的屏幕位置 → 叠上手机壳。

/// 选中的手机壳：机型 + 配色。壳图按 [PhoneSpec] 现画（见 `phone_spec.dart`），这里只给 FFmpeg 要用的尺寸。
class PhoneModel {
  PhoneModel(this.spec, [PhoneFinish? finish])
    : finish = finish != null && spec.finishes.contains(finish) ? finish : spec.finishes.first,
      landscape = false;

  PhoneModel._(this.spec, this.finish, this.landscape);

  /// 默认的壳：清单里第一个机型的第一种配色。
  factory PhoneModel.standard() => PhoneModel(phoneSpecs.first);

  /// 从设置里读回来（`机型id/配色名`），找不到就用默认。
  factory PhoneModel.parse(String? saved) {
    final parts = (saved ?? '').split('/');
    final spec = phoneSpecById(parts.first);
    if (spec == null) return PhoneModel.standard();
    final name = parts.length > 1 ? parts[1] : null;
    return PhoneModel(spec, spec.finishes.where((f) => f.name == name).firstOrNull);
  }

  final PhoneSpec spec;
  final PhoneFinish finish;

  /// 横放：竖着的壳逆时针转 90°，摄像头在左边。
  final bool landscape;

  /// 按素材的显示尺寸选方向：横的（宽大于高）用横放的手机，竖的、正方形、读不出尺寸的用竖放的。
  PhoneModel orientedFor(int? width, int? height) {
    final wide = width != null && height != null && width > height;
    return wide == landscape ? this : PhoneModel._(spec, finish, wide);
  }

  /// 存设置用（只记机型和配色，方向每个素材自己定）。
  String get key => '${spec.id}/${finish.name}';

  String get label => spec.label;

  late final PhoneLayout _layout = spec.layout;

  // 竖放时的壳和画面区域。画面区域比壳上的屏幕开口四周各大 [kScreenBleed] 像素、取整，
  // 多出来的被黑边盖住，开口边上不会漏出一道缝。
  int get _fw => _layout.frameWidth;
  int get _fh => _layout.frameHeight;
  int get _sx => _layout.screenX.floor() - kScreenBleed;
  int get _sy => _layout.screenY.floor() - kScreenBleed;
  int get _sw => (_layout.screenX + _layout.screenWidth).ceil() + kScreenBleed - _sx;
  int get _sh => (_layout.screenY + _layout.screenHeight).ceil() + kScreenBleed - _sy;

  // 横放：竖放图上的点 (x, y) 转到 (y, 竖放宽 - x)。
  int get frameWidth => landscape ? _fh : _fw;
  int get frameHeight => landscape ? _fw : _fh;
  int get screenX => landscape ? _sy : _sx;
  int get screenY => landscape ? _fw - _sx - _sw : _sy;
  int get screenWidth => landscape ? _sh : _sw;
  int get screenHeight => landscape ? _sw : _sh;

  int get cornerRadius => _layout.screenRadius.round() + kScreenBleed;

  @override
  bool operator ==(Object other) => other is PhoneModel && other.key == key && other.landscape == landscape;

  @override
  int get hashCode => Object.hash(key, landscape);
}

/// 画面比屏幕开口每边多出的像素。
const int kScreenBleed = 2;

const Set<String> protectImageExtensions = {'.png', '.jpg', '.jpeg', '.bmp', '.webp', '.gif'};
const Set<String> protectVideoExtensions = {'.mp4', '.avi', '.mov', '.mkv', '.wmv', '.flv'};

bool isProtectImage(String path) => protectImageExtensions.contains(p.extension(path).toLowerCase());
bool isProtectVideo(String path) => protectVideoExtensions.contains(p.extension(path).toLowerCase());

/// 圆角蒙版：白色圆角矩形、黑色外角，灰度 PNG（4.0 的 `rounded_rectangle` 蒙版，同样不做抗锯齿）。
List<String> roundedMaskArgs({required int width, required int height, required int radius, required String output}) {
  final r = radius;
  // 到最近圆角圆心的距离超过半径的点在角外。
  final dx = 'max(max($r-X,X-(W-1-$r)),0)';
  final dy = 'max(max($r-Y,Y-(H-1-$r)),0)';
  return [
    '-y',
    '-loglevel',
    'error',
    '-f',
    'lavfi',
    '-i',
    'color=c=black:s=${width}x$height:d=1',
    '-vf',
    "format=gray,geq=lum='if(lte($dx*$dx+$dy*$dy,$r*$r),255,0)'",
    '-frames:v',
    '1',
    output,
  ];
}

/// 把素材做成圆角画面的滤镜片段：输入 [input]（素材流）、[mask]（圆角蒙版，单帧），输出 `[$out]`，大小 [w]×[h]。
///
/// 与 4.0 的差异：非方形像素（DV 等）先还原比例，否则手机壳里的画面被拉宽；
/// 圆角蒙版与素材自己的透明通道相乘，而不是直接替换（透明 PNG、透明 ProRes 原本透明的地方以前会露出底色）。
/// [fit] 为 `increase` 时裁满格子（单个加壳），`decrease` 时完整放进格子、空处透明（拼贴）。
String _roundedChain(String input, String mask, int w, int h, String out, {String fit = 'increase', String pre = ''}) {
  final size = fit == 'increase'
      ? 'scale=$w:$h:force_original_aspect_ratio=increase:flags=lanczos,crop=$w:$h'
      : 'scale=$w:$h:force_original_aspect_ratio=decrease:flags=lanczos';
  final pad = fit == 'increase' ? '' : ',pad=$w:$h:(ow-iw)/2:(oh-ih)/2:color=black@0.0';
  return '[$input]${pre}scale=trunc(iw*sar/2)*2:ih,setsar=1,$size,format=rgba$pad,split[${out}c][${out}a];'
      '[${out}a]alphaextract[${out}al];'
      '[$mask]format=gray,scale=$w:$h[${out}m];'
      '[${out}al][${out}m]blend=all_mode=multiply[${out}am];'
      '[${out}c][${out}am]alphamerge[$out]';
}

/// 把输入画面做成“壳内圆角画面”的滤镜片段，再扩成壳图大小（屏幕外透明）。帧率和时长都跟随原视频。
String _screenChain(String input, String mask, PhoneModel m, String out, {String pre = ''}) =>
    '${_roundedChain(input, mask, m.screenWidth, m.screenHeight, '${out}r', pre: pre)};'
    '[${out}r]pad=${m.frameWidth}:${m.frameHeight}:${m.screenX}:${m.screenY}:color=black@0.0[$out]';

/// 单张图片加壳，输出 PNG（4.0 `ImageProcessTask`）。输入顺序：图片、蒙版、壳。
///
/// `-update 1`：输出只有一张图，文件名里的 `%03d` 之类不被当成序号模板（以前会写到另一个文件名上）。
List<String> framedImageArgs({
  required String input,
  required String mask,
  required String frame,
  required String output,
  required PhoneModel model,
}) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  input,
  '-i',
  mask,
  '-i',
  frame,
  '-filter_complex',
  '${_screenChain('0:V:0', '1:v', model, 'a')};[a][2:v]overlay=0:0:format=auto,format=rgba[out]',
  '-map',
  '[out]',
  '-frames:v',
  '1',
  '-update',
  '1',
  output,
];

/// 透明视频导出参数（4.0 `build_transparent_prores_args`，README 写明的正式版默认策略）：
/// ProRes 4444、yuva444p10le、8 位 alpha、q 24、最长边 1280、保持原帧率。
const int kTransparentMaxEdge = 1280;
const int kTransparentQscale = 24;

String transparentScaleFilter() =>
    "scale='if(gt(max(iw,ih),$kTransparentMaxEdge),if(gte(iw,ih),$kTransparentMaxEdge,-2),iw)'"
    ":'if(gt(max(iw,ih),$kTransparentMaxEdge),if(gte(ih,iw),$kTransparentMaxEdge,-2),ih)'";

List<String> transparentProresArgs({int threads = 8}) => [
  '-c:v',
  'prores_ks',
  '-profile:v',
  '4444',
  '-pix_fmt',
  'yuva444p10le',
  '-alpha_bits',
  '8',
  '-vendor',
  'ap10',
  '-threads',
  '$threads',
  '-q:v',
  '$kTransparentQscale',
  '-movflags',
  '+faststart',
];

/// 透明视频怎么编。按优先级：
/// * [hevcQuality]：Mac 的硬件 HEVC 带透明（苹果的“HEVC with Alpha”），按画质编码。实测 8 秒、壳原尺寸 1370×2720 约 3.4 MB，
///   同一段用 ProRes 4444 压到 1280 还要 24 MB；Final Cut、剪映等 Mac 上的剪辑软件都认透明。只有 Apple 芯片能按画质编；
/// * [hevcBitrate]：同上，按码率编（Intel Mac 的 VideoToolbox 不支持按画质）；
/// * [prores]：ProRes 4444（4.0 的做法），没有 VideoToolbox 的机器（Windows）用它。体积大，所以最长边压到 [kTransparentMaxEdge]。
enum TransparentEncoding {
  hevcQuality,
  hevcBitrate,
  prores;

  bool get hevc => this != prores;

  /// [EncoderProbe] 里的候选名。
  static TransparentEncoding byName(String name) =>
      values.firstWhere((e) => e.name == name, orElse: () => TransparentEncoding.prores);
}

/// HEVC 带透明的画质（VideoToolbox 的 -q:v，0～100）。60 和 ProRes 对比肉眼看不出差别（SSIM 0.990），70 体积翻倍、几乎没有提升。
const int kTransparentHevcQuality = 60;

/// 透明那一层的画质（0～1）。默认 0 时边缘的半透明会糊，0.9 下圆角边缘和 ProRes 一样干净。
const double kTransparentAlphaQuality = 0.9;

/// 按码率编时的码率：壳原尺寸 60 画质实测约 3.5 Mbps，留足余量。
const String kTransparentHevcBitrate = '8M';

List<String> transparentHevcArgs({required bool quality}) => [
  '-c:v',
  'hevc_videotoolbox',
  '-pix_fmt',
  'bgra',
  '-alpha_quality',
  '$kTransparentAlphaQuality',
  ...(quality ? ['-q:v', '$kTransparentHevcQuality'] : ['-b:v', kTransparentHevcBitrate]),
  // hvc1：苹果的播放器和剪辑软件只认这个标记的 HEVC。
  '-tag:v',
  'hvc1',
  '-movflags',
  '+faststart',
];

List<String> transparentVideoArgs(TransparentEncoding encoding, {int threads = 8}) => switch (encoding) {
  TransparentEncoding.hevcQuality => transparentHevcArgs(quality: true),
  TransparentEncoding.hevcBitrate => transparentHevcArgs(quality: false),
  TransparentEncoding.prores => transparentProresArgs(threads: threads),
};

/// 试编一小段半透明画面，看这台机器能不能用 [encoding]。
List<String> transparentTestArgs(TransparentEncoding encoding) => [
  '-f',
  'lavfi',
  '-i',
  'color=c=red@0.5:s=128x128:d=0.2,format=rgba',
  ...transparentVideoArgs(encoding).where((a) => a != '+faststart' && a != '-movflags'),
  '-f',
  'null',
  '-',
];

/// 透明视频最后一步：ProRes 压到 [kTransparentMaxEdge]，HEVC 保持壳的原尺寸。
String _finish(TransparentEncoding encoding) => encoding.hevc ? '' : ',${transparentScaleFilter()}';

/// 单个视频加壳，输出透明 MOV（[encoding] 见 [TransparentEncoding]），保留音频（4.0 `OptimizedVideoProcessTask`）。
/// [toSdr]：HDR 原片先转成普通画面再套壳（壳是普通画面，混在一起 HDR 会发灰）。
///
/// [copyAudio] 为 true 时原样拷贝音频，失败时由执行层用 AAC 128k 重试（4.0 `extract_audio` 的做法）。
/// [videoEnd] 是画面结束的时间：音轨比画面长时声音截到这里，不留一段只有壳、停在最后一帧的尾巴。
List<String> framedVideoArgs({
  required String input,
  required String mask,
  required String frame,
  required String output,
  required PhoneModel model,
  bool copyAudio = true,
  int threads = 8,
  double? videoEnd,
  TransparentEncoding encoding = TransparentEncoding.prores,
  HdrTransfer? toSdr,
}) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  input,
  '-i',
  mask,
  '-i',
  frame,
  '-filter_complex',
  '${_screenChain('0:V:0', '1:v', model, 'a', pre: toSdr == null ? '' : '${hdrToSdrFilter(toSdr)},')};'
      '[a][2:v]overlay=0:0:format=auto${_finish(encoding)}[out]',
  '-map',
  '[out]',
  '-map',
  '0:a?',
  ...transparentVideoArgs(encoding, threads: threads),
  ...(copyAudio ? ['-c:a', 'copy'] : ['-c:a', 'aac', '-b:a', '128k']),
  if (videoEnd != null && videoEnd > 0) ...['-t', videoEnd.toStringAsFixed(6)],
  output,
];

// ---------------------------------------------------------------------------
// 图片拼贴
// ---------------------------------------------------------------------------

/// 图片拼贴布局（4.0 `create_horizontal_collage` / `create_grid_collage`）：
/// 2~3 张横排（横放的手机上下排），4 张以上按 ceil(√n) 列网格；间距 50。
({int width, int height, List<(int, int)> positions}) imageCollageLayout(int count, int itemWidth, int itemHeight) {
  const gap = 50;
  // 横放的手机（宽大于高）2～3 台上下排，不然拼出来是一长条。
  if (count <= 3 && itemWidth > itemHeight) {
    return (
      width: itemWidth,
      height: count * itemHeight + (count - 1) * gap,
      positions: [for (var i = 0; i < count; i++) (0, i * (itemHeight + gap))],
    );
  }
  if (count <= 3) {
    return (
      width: count * itemWidth + (count - 1) * gap,
      height: itemHeight,
      positions: [for (var i = 0; i < count; i++) (i * (itemWidth + gap), 0)],
    );
  }
  final cols = math.sqrt(count).ceil();
  final rows = (count + cols - 1) ~/ cols;
  return (
    width: cols * itemWidth + (cols - 1) * gap,
    height: rows * itemHeight + (rows - 1) * gap,
    positions: [for (var i = 0; i < count; i++) ((i % cols) * (itemWidth + gap), (i ~/ cols) * (itemHeight + gap))],
  );
}

/// 原尺寸拼贴画布最多多少像素（约 2 亿，RGBA 约 800MB）。100 张 iOS 截图原尺寸拼起来近 4 亿像素，普通电脑会卡死或内存不足。
const int kCollageMaxPixels = 200000000;

/// 压缩拼贴时，先把每张缩到让整张画布不超过这么多像素再拼（最后还要压到 2MB 以内，不必先拼出原尺寸大图）。
const int kCollageCompressPixels = 16000000;

/// 把已加壳的 PNG 按布局拼到透明画布上。[scale] 小于 1 时每张先等比缩小，布局坐标按缩小后的尺寸给。
List<String> imageCollageArgs({
  required List<String> inputs,
  required int width,
  required int height,
  required List<(int, int)> positions,
  required String output,
  double scale = 1,
  int? itemWidth,
}) {
  final filters = <String>['color=c=black@0.0:s=${width}x$height:d=1,format=rgba[c0]'];
  for (var i = 0; i < inputs.length; i++) {
    final (x, y) = positions[i];
    final pre = scale < 1 && itemWidth != null ? '[$i:v]scale=$itemWidth:-1:flags=lanczos[s$i];' : '';
    final src = pre.isEmpty ? '[$i:v]' : '[s$i]';
    filters.add('$pre[c$i]${src}overlay=$x:$y:format=auto[c${i + 1}]');
  }
  return [
    '-y',
    '-loglevel',
    'error',
    for (final input in inputs) ...['-i', input],
    '-filter_complex',
    filters.join(';'),
    '-map',
    '[c${inputs.length}]',
    '-frames:v',
    '1',
    '-update',
    '1',
    output,
  ];
}

/// 等比缩小 PNG（压缩到目标大小以内时用）。
List<String> scalePngArgs({required String input, required String output, required double scale, int minSide = 100}) =>
    [
      '-y',
      '-loglevel',
      'error',
      '-i',
      input,
      '-vf',
      "scale='max($minSide,trunc(iw*${scale.toStringAsFixed(4)}))':-1:flags=lanczos",
      '-frames:v',
      '1',
      '-update',
      '1',
      output,
    ];

/// 单图/批量的体积目标：严格小于 1.95MB（4.0 `optimize_image_size`）。
const int kFramedImageTargetBytes = (1.95 * 1024 * 1024) ~/ 1;

/// 4.0 `optimize_image_size` 第一次缩放比例：√(目标/当前) × 0.9。之后每次再缩到 0.8。
double framedImageShrink(int currentBytes, {bool firstPass = true}) =>
    firstPass ? math.sqrt(kFramedImageTargetBytes / currentBytes) * 0.9 : 0.8;

/// 拼贴的体积目标：2MB × 0.95（4.0 `optimize_collage_image`）。
const int kCollageTargetBytes = (2 * 1024 * 1024 * 0.95) ~/ 1;

/// 4.0 `optimize_collage_image`：第一次 √(目标/当前) × 0.9（不小于 0.5），第二次 √(目标/当前) × 0.9。
double collageShrink(int currentBytes, {bool firstPass = true}) {
  final s = math.sqrt(kCollageTargetBytes / currentBytes) * 0.9;
  return firstPass ? math.max(s, 0.5) : s;
}

// ---------------------------------------------------------------------------
// 视频拼贴
// ---------------------------------------------------------------------------

/// 视频拼贴里的一块。坐标相对壳图左上角。
class CollageTile {
  const CollageTile(this.x, this.y, this.width, this.height);

  final int x;
  final int y;
  final int width;
  final int height;

  @override
  bool operator ==(Object other) =>
      other is CollageTile && other.x == x && other.y == y && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);

  @override
  String toString() => 'Tile($x,$y ${width}x$height)';
}

/// 视频拼贴布局，逐行移植 4.0 `calculate_collage_layout`（2 个上下、3 个上一下二、4 个田字格，留 10 像素间隔）。
///
/// 4.0 计算的是相对屏幕区域的坐标，但直接贴在壳图画布上，少加了屏幕偏移，拼贴整体偏左上约 100 像素；
/// 5.0 加上屏幕偏移，让拼贴落在屏幕里。宽高取偶数以便编码。
List<CollageTile> videoCollageLayout(List<double> aspects, PhoneModel m) {
  final bw = m.screenWidth, bh = m.screenHeight;
  final tiles = <CollageTile>[];
  CollageTile tile(int x, int y, int w, int h) =>
      CollageTile(m.screenX + x, m.screenY + y, math.max(2, w - w % 2), math.max(2, h - h % 2));

  switch (aspects.length) {
    case 2:
      final per = bh ~/ 2;
      for (var i = 0; i < 2; i++) {
        var h = per - 10;
        var w = (h * aspects[i]).toInt();
        if (w > bw) {
          w = bw;
          h = (w / aspects[i]).toInt();
        }
        tiles.add(tile((bw - w) ~/ 2, i * per + (per - h) ~/ 2, w, h));
      }
    case 3:
      final topH = bh ~/ 2, bottomH = bh ~/ 2, bottomW = bw ~/ 2;
      var h = topH - 10;
      var w = (h * aspects[0]).toInt();
      if (w > bw) {
        w = bw;
        h = (w / aspects[0]).toInt();
      }
      tiles.add(tile((bw - w) ~/ 2, (topH - h) ~/ 2, w, h));
      for (var i = 1; i < 3; i++) {
        var vw = bottomW - 10;
        var vh = (vw / aspects[i]).toInt();
        if (vh > bottomH) {
          vh = bottomH - 10;
          vw = (vh * aspects[i]).toInt();
        }
        tiles.add(tile((i - 1) * bottomW + (bottomW - vw) ~/ 2, topH + (bottomH - vh) ~/ 2, vw, vh));
      }
    case 4:
      final cw = bw ~/ 2, ch = bh ~/ 2;
      for (var i = 0; i < 4; i++) {
        final row = i ~/ 2, col = i % 2;
        var vw = cw - 10;
        var vh = (vw / aspects[i]).toInt();
        if (vh > ch - 10) {
          vh = ch - 10;
          vw = (vh * aspects[i]).toInt();
        }
        tiles.add(tile(col * cw + (cw - vw) ~/ 2, row * ch + (ch - vh) ~/ 2, vw, vh));
      }
    default:
      throw ArgumentError('视频拼贴功能支持2-4个视频');
  }
  return tiles;
}

/// 视频拼贴：每个视频缩放进自己的格子（不足处透明）、圆角，按格子位置贴到透明画布，最后叠壳；
/// 时长取最长的视频，短视频播完后该格子消失（与 4.0 相同）；不带音频（与 4.0 相同）。
///
/// 输入顺序：各视频、各格子的蒙版、壳。帧率取各视频最高帧率（4.0 的 max_fps），最多 60
/// （可变帧率素材报的帧率可能是 1000，6 秒拼贴会编出 6000 帧）。
/// 每路先把画面起点归零（画面晚于音轨开始的素材，以前格子开头会空着），时长取各路画面本身最长的那个。
List<String> videoCollageArgs({
  required List<String> videos,
  required List<String> masks,
  required List<CollageTile> tiles,
  required String frame,
  required PhoneModel model,
  required double durationSeconds,
  required double fps,
  required String output,
  int threads = 8,
  TransparentEncoding encoding = TransparentEncoding.prores,
  List<HdrTransfer?> toSdr = const [],
}) {
  final n = videos.length;
  final rate = fps.isFinite && fps >= 1 && fps <= 120 ? math.min(fps, 60.0) : 30.0;
  final filters = <String>[
    'color=c=black@0.0:s=${model.frameWidth}x${model.frameHeight}:d=${durationSeconds.toStringAsFixed(3)}'
        ':r=${rate.toStringAsFixed(3)},format=rgba[c0]',
  ];
  for (var i = 0; i < n; i++) {
    final t = tiles[i];
    filters
      ..add(
        _roundedChain(
          '$i:V:0',
          '${n + i}:v',
          t.width,
          t.height,
          'r$i',
          fit: 'decrease',
          pre: 'setpts=PTS-STARTPTS,${i < toSdr.length && toSdr[i] != null ? '${hdrToSdrFilter(toSdr[i]!)},' : ''}',
        ),
      )
      ..add('[c$i][r$i]overlay=${t.x}:${t.y}:format=auto:eof_action=pass[c${i + 1}]');
  }
  filters.add('[c$n][${2 * n}:v]overlay=0:0:format=auto${_finish(encoding)}[out]');
  return [
    '-y',
    '-loglevel',
    'error',
    for (final v in videos) ...['-i', v],
    // 蒙版和壳都是单帧图片：alphamerge / overlay 会重复使用最后一帧，视频结束时对应格子也随之结束。
    for (final m in masks) ...['-i', m],
    '-i',
    frame,
    '-filter_complex',
    filters.join(';'),
    '-map',
    '[out]',
    '-an',
    ...transparentVideoArgs(encoding, threads: threads),
    output,
  ];
}

// ---------------------------------------------------------------------------
// 命名（与 4.0 相同）
// ---------------------------------------------------------------------------

String _stamp(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// `已加壳_采访_20261129183005.png` / `.mov`
String framedOutputName(String input, DateTime now, {required bool video}) =>
    '已加壳_${p.basenameWithoutExtension(input)}_${_stamp(now)}${video ? '.mov' : '.png'}';

/// 批量图片目录 `非丨已处理完毕_时间`，批量视频目录 `视频丨已处理完毕_时间`。
String framedBatchFolder(DateTime now, {required bool video}) => '${video ? '视频丨已处理完毕' : '非丨已处理完毕'}_${_stamp(now)}';

/// `已加壳_组合_时间.png`
String imageCollageName(DateTime now) => '已加壳_组合_${_stamp(now)}.png';

/// `视频拼贴_时间.mov`
String videoCollageName(DateTime now) => '视频拼贴_${_stamp(now)}.mov';

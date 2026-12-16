import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:path/path.dart' as p;

import '../split/split.dart' show H264Encoder, h264EncodeArgs;
import '../video_rate.dart';

/// 水印：给视频加随机位置、倾斜、半透明的文字水印。效果参数沿用 4.0 的 `watermark_tab.py`。
///
/// 4.0 用 OpenCV 逐帧解码、Pillow 画字、mp4v 重新编码，再把音频拷回去；Mac 上因为字体写死成微软雅黑，
/// 实际只能画出很小的默认字体。5.0 把水印文字先画成透明 PNG（由应用层绘制），再用 FFmpeg 一条命令叠加。

/// 4.0 水印页认的视频格式。
const Set<String> watermarkVideoExtensions = {
  '.mp4', '.avi', '.mov', '.mkv', '.wmv', '.flv', '.webm', '.m4v', //
  '.mpeg', '.mpg', '.3gp', '.rmvb', '.ts', '.mts', '.m2ts',
};

bool isWatermarkVideo(String path) => watermarkVideoExtensions.contains(p.extension(path).toLowerCase());

/// 能当水印的图片（5.19 起）：自己的 logo、头像。PNG / WebP 带透明底的效果最好。
const Set<String> watermarkImageExtensions = {'.png', '.jpg', '.jpeg', '.webp'};

bool isWatermarkImage(String path) => watermarkImageExtensions.contains(p.extension(path).toLowerCase());

/// 图片水印画多大：大小倍数为 1 时面积约占画面的 1/60（1080×1920 的画面里，方形 logo 边长约 186 像素），
/// 再乘大小倍数；平铺再乘 [kWatermarkTileScale]。保持图片自己的宽高比。
///
/// 和文字一样，[width]、[height] 一律用成片的尺寸，预览图由调用方按缩小的比例再乘。
(double, double) watermarkImageSize(WatermarkStyle style, int width, int height, int imageWidth, int imageHeight) {
  if (width <= 0 || height <= 0 || imageWidth <= 0 || imageHeight <= 0) return (1, 1);
  final k =
      math.sqrt(width * height / 60 / (imageWidth * imageHeight)) *
      style.scale *
      (style.tiled ? kWatermarkTileScale : 1);
  var w = imageWidth * k, h = imageHeight * k;
  // 特别扁或特别长的图（横幅）按面积算会比画面还宽：长边不超过画面短边的九成（平铺是四成半），整体缩小。
  final limit = math.min(width, height) * (style.tiled ? 0.45 : 0.9);
  final over = math.max(w, h) / limit;
  if (over > 1) {
    w /= over;
    h /= over;
  }
  return (math.max(1.0, w), math.max(1.0, h));
}

/// 默认节奏：每 5 秒一个周期，前 2 秒显示水印，后 3 秒隐藏（4.0：显示 2 秒、间隔 3 秒）。
const int kWatermarkShowSeconds = 2;
const int kWatermarkCycleSeconds = 5;

/// 默认逆时针倾斜 21°（4.0 的 `rotate(21)`）。
const double kWatermarkAngleDegrees = 21;

/// 默认 50% 不透明（4.0 的 `alpha = 0.5`）。
const double kWatermarkOpacity = 0.5;

/// 水印放在哪。
enum WatermarkPlacement {
  roam('随机'),
  fixed('固定'),
  tile('平铺');

  const WatermarkPlacement(this.label);
  final String label;
}

/// 文字边缘：浅色字配深色边、深色字配浅色边，亮的暗的画面上都看得清。
enum WatermarkEdge {
  none('无'),
  outline('描边'),
  shadow('阴影');

  const WatermarkEdge(this.label);
  final String label;
}

/// 固定位置的九个点，按从左到右、从上到下排列。
enum WatermarkAnchor {
  topLeft('左上角', 0, 0),
  top('上边', 1, 0),
  topRight('右上角', 2, 0),
  left('左边', 0, 1),
  center('正中', 1, 1),
  right('右边', 2, 1),
  bottomLeft('左下角', 0, 2),
  bottom('下边', 1, 2),
  bottomRight('右下角', 2, 2);

  const WatermarkAnchor(this.label, this.column, this.row);
  final String label;
  final int column;
  final int row;
}

/// 平铺的疏密：相邻两个水印之间空多少个字号。
enum WatermarkDensity {
  loose('疏', 5.0),
  normal('适中', 3.0),
  dense('密', 1.6);

  const WatermarkDensity(this.label, this.gap);
  final String label;
  final double gap;
}

/// 水印的样式、位置和节奏（5.14 起可调；此前全部写死为黑色、50%、21°、随机位置、显示 2 秒隐藏 3 秒）。
class WatermarkStyle {
  const WatermarkStyle({
    this.color = 0xFFFFFF,
    this.opacity = kWatermarkOpacity,
    this.scale = 1,
    this.angle = kWatermarkAngleDegrees,
    this.bold = false,
    this.edge = WatermarkEdge.shadow,
    this.placement = WatermarkPlacement.roam,
    this.anchor = WatermarkAnchor.bottomRight,
    this.density = WatermarkDensity.normal,
    this.always = false,
    this.showSeconds = kWatermarkShowSeconds,
    this.hideSeconds = kWatermarkCycleSeconds - kWatermarkShowSeconds,
  });

  /// 4.0 的样子：黑字、没有边缘。
  static const WatermarkStyle legacy = WatermarkStyle(color: 0x000000, edge: WatermarkEdge.none);

  static const double minOpacity = 0.1, maxOpacity = 1;
  static const double minScale = 0.5, maxScale = 2.5;
  static const double minAngle = -45, maxAngle = 45;
  static const int maxShowSeconds = 60, maxHideSeconds = 120;

  /// 文字颜色 0xRRGGBB。
  final int color;
  final double opacity;

  /// 大小倍数：1 是“文字外框约占画面 1/150”。
  final double scale;

  /// 逆时针倾斜的角度。
  final double angle;
  final bool bold;
  final WatermarkEdge edge;
  final WatermarkPlacement placement;
  final WatermarkAnchor anchor;
  final WatermarkDensity density;

  /// 一直显示；否则显示 [showSeconds] 秒、隐藏 [hideSeconds] 秒，循环。
  final bool always;
  final int showSeconds;
  final int hideSeconds;

  /// 随机位置多久换一次；一直显示时按默认的 5 秒。
  int get cycleSeconds => always ? kWatermarkCycleSeconds : showSeconds + hideSeconds;

  bool get tiled => placement == WatermarkPlacement.tile;

  /// 决定水印图长什么样的那部分（位置、节奏不影响图本身）。
  String get imageKey =>
      '${color.toRadixString(16)}_${(opacity * 100).round()}_${(scale * 100).round()}_${(angle * 10).round()}'
      '_${bold ? 1 : 0}_${edge.name}_${tiled ? 'tile_${density.name}' : 'one'}';

  WatermarkStyle copyWith({
    int? color,
    double? opacity,
    double? scale,
    double? angle,
    bool? bold,
    WatermarkEdge? edge,
    WatermarkPlacement? placement,
    WatermarkAnchor? anchor,
    WatermarkDensity? density,
    bool? always,
    int? showSeconds,
    int? hideSeconds,
  }) => WatermarkStyle(
    color: (color ?? this.color) & 0xFFFFFF,
    opacity: (opacity ?? this.opacity).clamp(minOpacity, maxOpacity).toDouble(),
    scale: (scale ?? this.scale).clamp(minScale, maxScale).toDouble(),
    angle: (angle ?? this.angle).clamp(minAngle, maxAngle).toDouble(),
    bold: bold ?? this.bold,
    edge: edge ?? this.edge,
    placement: placement ?? this.placement,
    anchor: anchor ?? this.anchor,
    density: density ?? this.density,
    always: always ?? this.always,
    showSeconds: (showSeconds ?? this.showSeconds).clamp(1, maxShowSeconds),
    hideSeconds: (hideSeconds ?? this.hideSeconds).clamp(1, maxHideSeconds),
  );

  Map<String, Object?> toJson() => {
    'color': color,
    'opacity': opacity,
    'scale': scale,
    'angle': angle,
    'bold': bold,
    'edge': edge.name,
    'placement': placement.name,
    'anchor': anchor.name,
    'density': density.name,
    'always': always,
    'show': showSeconds,
    'hide': hideSeconds,
  };

  /// 读存下来的设置：缺的、类型不对的、超范围的都退回默认值或收进范围，坏文件不会让水印页打不开。
  factory WatermarkStyle.fromJson(Object? json) {
    if (json is! Map) return const WatermarkStyle();
    T? pick<T extends Enum>(List<T> values, Object? name) {
      for (final v in values) {
        if (v.name == name) return v;
      }
      return null;
    }

    double? number(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
    final show = number(json['show']), hide = number(json['hide']), color = number(json['color']);
    return const WatermarkStyle().copyWith(
      // 不是 0x000000～0xFFFFFF 的颜色不要，免得被截成别的颜色。
      color: color != null && color >= 0 && color <= 0xFFFFFF ? color.toInt() : null,
      opacity: number(json['opacity']),
      scale: number(json['scale']),
      angle: number(json['angle']),
      bold: json['bold'] is bool ? json['bold'] as bool : null,
      edge: pick(WatermarkEdge.values, json['edge']),
      placement: pick(WatermarkPlacement.values, json['placement']),
      anchor: pick(WatermarkAnchor.values, json['anchor']),
      density: pick(WatermarkDensity.values, json['density']),
      always: json['always'] is bool ? json['always'] as bool : null,
      showSeconds: show?.round(),
      hideSeconds: hide?.round(),
    );
  }

  /// 逐项比较（不能借用 [imageKey]：不平铺时它不含疏密，两个疏密不同的样式会被当成一样）。
  @override
  bool operator ==(Object other) =>
      other is WatermarkStyle &&
      other.color == color &&
      other.opacity == opacity &&
      other.scale == scale &&
      other.angle == angle &&
      other.bold == bold &&
      other.edge == edge &&
      other.placement == placement &&
      other.anchor == anchor &&
      other.density == density &&
      other.always == always &&
      other.showSeconds == showSeconds &&
      other.hideSeconds == hideSeconds;

  @override
  int get hashCode => Object.hash(
    color,
    opacity,
    scale,
    angle,
    bold,
    edge,
    placement,
    anchor,
    density,
    always,
    showSeconds,
    hideSeconds,
  );

  /// 会不会改变预览图：节奏不会（预览是一张静止的图）；九宫格的点只在“固定”时有影响。
  bool looksSameAs(WatermarkStyle other) =>
      other.imageKey == imageKey &&
      other.placement == placement &&
      (placement != WatermarkPlacement.fixed || other.anchor == anchor);
}

/// 平铺时单个水印比单独一个时小一些，铺满了才不挡画面。
const double kWatermarkTileScale = 0.6;

/// 最多存多少套预设、名字最长多少个字。
const int kWatermarkPresetLimit = 12, kWatermarkPresetNameLimit = 12;

/// 样式预设（5.20 起）：起个名字把一套样式存下来，下次一键换上。只存样式，不存水印文字和图片。
class WatermarkPreset {
  const WatermarkPreset(this.name, this.style);

  final String name;
  final WatermarkStyle style;

  Map<String, Object?> toJson() => {'name': name, 'style': style.toJson()};
}

/// 预设的名字：去掉首尾空格和换行，太长的截到 [kWatermarkPresetNameLimit] 个字。
String watermarkPresetName(String raw) {
  final name = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  // 按看得见的字数算（和输入框一样），表情、带声调的字不会被拦腰截断。
  final chars = name.characters;
  return chars.length <= kWatermarkPresetNameLimit ? name : chars.take(kWatermarkPresetNameLimit).toString().trim();
}

/// 读存下来的预设：坏的、没名字的、重名的（留第一个）跳过，最多 [kWatermarkPresetLimit] 套；坏文件不会让水印页打不开。
List<WatermarkPreset> watermarkPresetsFromJson(Object? json) {
  if (json is! List) return const [];
  final out = <WatermarkPreset>[];
  for (final item in json) {
    if (item is! Map || item['name'] is! String || item['style'] is! Map) continue;
    final name = watermarkPresetName(item['name'] as String);
    if (name.isEmpty || out.any((x) => x.name == name)) continue;
    out.add(WatermarkPreset(name, WatermarkStyle.fromJson(item['style'])));
    if (out.length == kWatermarkPresetLimit) break;
  }
  return out;
}

/// 把 [preset] 存进 [presets]：同名的原地换掉，否则加在最后。满了又不是同名时返回 null。
List<WatermarkPreset>? watermarkPresetsWith(List<WatermarkPreset> presets, WatermarkPreset preset) {
  final at = presets.indexWhere((x) => x.name == preset.name);
  if (at >= 0) return [...presets]..[at] = preset;
  if (presets.length >= kWatermarkPresetLimit) return null;
  return [...presets, preset];
}

/// 按样式算出的字号：基础字号 × 大小倍数，平铺再乘 [kWatermarkTileScale]。
///
/// [width]、[height] 一律用成片的尺寸；预览图是缩小过的，由调用方把结果乘上缩小的比例。
/// 这里不再设像素上下限（基础字号已有 12～400），否则缩小的预览先碰到下限，和成片就不成比例了。
double watermarkStyledFontSize(WatermarkStyle style, int width, int height, String text) =>
    watermarkFontSize(width, height, text) * style.scale * (style.tiled ? kWatermarkTileScale : 1);

/// 水印字号：让文字外框面积约等于画面面积的 1/150（4.0 的 `calculate_font_scale`）。
///
/// 中日韩字符按 1 个字宽计，其余按 0.55 个字宽，行高按 1.25 倍字号估算。
double watermarkFontSize(int width, int height, String text) {
  var units = 0.0;
  for (final rune in text.runes) {
    units += _isWide(rune) ? 1.0 : 0.55;
  }
  if (units <= 0 || width <= 0 || height <= 0) return 12;
  final size = math.sqrt(width * height / 150 / (units * 1.25));
  return size.clamp(12, 400).toDouble();
}

bool _isWide(int rune) =>
    (rune >= 0x2E80 && rune <= 0x9FFF) || // 中日韩
    (rune >= 0xAC00 && rune <= 0xD7AF) || // 韩文
    (rune >= 0xF900 && rune <= 0xFAFF) ||
    (rune >= 0xFF00 && rune <= 0xFFEF); // 全角

/// 水印位置怎么取。
sealed class WatermarkPosition {
  const WatermarkPosition();
}

/// 每个周期换一个位置。FFmpeg 表达式里没有按周期取随机数的函数，这里用周期序号做伪随机哈希，
/// [seed] 每个视频随机一个，保证不同视频位置不同。
class PerCyclePosition extends WatermarkPosition {
  const PerCyclePosition(this.seed);
  final int seed;
}

/// 固定在一个随机点（预览用），[x]、[y] 为 0~1 的随机数。
class FixedPosition extends WatermarkPosition {
  const FixedPosition(this.x, this.y);
  final double x;
  final double y;
}

/// 固定位置时离画面边缘的距离：短边的 4%。
const double kWatermarkMargin = 0.04;

/// 叠加滤镜。[position] 只在“随机”时用到：水印中心落在画面中间一半的区域内（4.0：距边缘各 1/4 以内随机）；
/// “固定”贴着九个点之一，离边缘留短边的 4%；“平铺”的水印图和画面一样大，从左上角盖上去。
/// 三种都保证水印不出画面。[timed] 为 false（预览）时不按时间开关。
String watermarkOverlayFilter(
  WatermarkPosition position, {
  bool timed = true,
  WatermarkStyle style = WatermarkStyle.legacy,
  bool tenBit = false,
}) {
  final cycle = style.cycleSeconds;
  final String x, y;
  switch (style.placement) {
    case WatermarkPlacement.tile:
      x = '0';
      y = '0';
    case WatermarkPlacement.fixed:
      const m = 'min(W,H)*$kWatermarkMargin';
      final ax = [m, '(W-w)/2', 'W-w-$m'][style.anchor.column];
      final ay = [m, '(H-h)/2', 'H-h-$m'][style.anchor.row];
      x = 'clip($ax,0,max(0,W-w))';
      y = 'clip($ay,0,max(0,H-h))';
    case WatermarkPlacement.roam:
      final (String rx, String ry) = switch (position) {
        PerCyclePosition(:final seed) => (
          _hash('floor(t/$cycle)+$seed', '12.9898'),
          _hash('floor(t/$cycle)+$seed', '78.233'),
        ),
        FixedPosition(x: final fx, y: final fy) => (fx.toStringAsFixed(4), fy.toStringAsFixed(4)),
      };
      x = 'clip(W/4+($rx)*W/2-w/2,0,max(0,W-w))';
      y = 'clip(H/4+($ry)*H/2-h/2,0,max(0,H-h))';
  }
  final enable = timed && !style.always ? ":enable='lt(mod(t,$cycle),${style.showSeconds})'" : '';
  // 保留 HDR 时在 10 位里叠，不先降成 8 位。
  return "overlay=x='$x':y='$y'${tenBit ? ':format=yuv420p10' : ''}$enable";
}

/// 0~1 的伪随机数：fract(sin(n × k) × 43758.5453)。整个表达式放在单引号里，逗号和分号不用再转义。
String _hash(String n, String k) => 'st(0,sin(($n)*$k)*43758.5453);ld(0)-floor(ld(0))';

/// 叠加前先把画面整理成方形像素、偶数宽高：DV 等非方形像素的素材先还原显示比例（水印图按显示尺寸画，
/// 直接叠上去会被播放器拉扁），奇数宽高裁掉 1 像素（否则所有 H.264 编码器都会失败）。
/// `0:V:0` 是第一条“真正的”视频流，跳过内嵌封面图。手机竖拍的旋转由 FFmpeg 解码时自动转正。
///
/// 原片是 HDR 时：[toSdr] 先转成普通画面；[keep] 保留 HDR，统一成 10 位。
String _watermarkBaseFor({HdrTransfer? toSdr, HdrTransfer? keep, String shrink = ''}) =>
    '[0:V:0]$shrink${toSdr != null ? '${hdrToSdrFilter(toSdr)},' : ''}scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1'
    '${keep != null ? ',format=yuv420p10le,${hdrTagFilter(keep)},$dropDolbyVisionFilter' : ''}[base]';

/// 保留 HDR 时水印图先处理一下再叠：按普通白色在 HDR 信号里的位置压暗（否则白色水印在 HDR 屏幕上亮得刺眼），
/// 按 BT.2020 换成 10 位。返回滤镜和处理后的标签；不用处理时标签就是 `[1:v]`。
///
/// [exact]（FFmpeg 带 zscale 时）按色彩科学来：sRGB 还原成线性光，换到 BT.2020 色域，普通白色放在 203 尼特，
/// 再编成 HLG / PQ——彩色的 logo 颜色不偏，中间调也不会发暗（实测白色落在信号的 0.75 / 0.58，透明底原样保留）。
/// 否则退回粗略的做法：三个通道直接乘一个系数，白色、黑色是对的，彩色会偏一些。
(String, String) _watermarkImageFor(HdrTransfer? hdr, {bool exact = false}) {
  if (hdr == null) return ('', '[1:v]');
  if (exact) {
    return (
      '[1:v]format=gbrap,zscale=pin=bt709:tin=iec61966-2-1:rin=full:p=bt2020:t=${hdr.ffmpegName}:m=bt2020nc:r=limited'
          ':npl=203,format=yuva420p10le[wmk];',
      '[wmk]',
    );
  }
  final k = hdr.white.toStringAsFixed(2);
  return (
    '[1:v]colorchannelmixer=rr=$k:gg=$k:bb=$k,scale=out_color_matrix=bt2020nc:out_range=tv,format=yuva420p10le[wmk];',
    '[wmk]',
  );
}

/// 叠加的两路输入。平铺的水印图要和底图一样大：图是按探测到的尺寸画的，个别素材（奇数宽高、非方形像素又带旋转）
/// 和滤镜实际算出的底图差几个像素甚至更多，这里按底图把它对齐，免得右边、下边露出一条没有水印的地方。
String _overlayChain(WatermarkStyle style, [String image = '[1:v]']) =>
    style.tiled ? '$image[base]scale2ref[wm][fit];[fit][wm]' : '[base]$image';

/// 输出到 mp4/mov 时能直接拷贝的音频编码；其他（WMA、Vorbis、Cook、PCM 等）拷贝必然失败，直接转 AAC，
/// 免得每个文件先失败一次、再连同画面一起退回 CPU 编码。
const Set<String> _mp4AudioCodecs = {'aac', 'mp3', 'ac3', 'eac3', 'alac'};

/// 音频能否原样拷贝进 [output]。[audioCodec] 未知时按能拷贝处理（失败时执行层用回退参数重试）。
bool watermarkCanCopyAudio(String? audioCodec, String output) {
  if (audioCodec == null) return true;
  final ext = p.extension(output).toLowerCase();
  if (ext == '.mkv') return true;
  return _mp4AudioCodecs.contains(audioCodec);
}

/// 给整段视频加水印的 FFmpeg 参数。[overlayPng] 是已经画好、倾斜过的透明水印图。
///
/// 原片是 HDR 时：[rate] 要求保留（[VideoRate.hdr]）就在 10 位里叠水印、出 HDR 成片；[toSdr] 则先转成普通画面。
///
/// [copyAudio] 为 true 时原样拷贝音频（4.0 的做法），否则转成 AAC；拷贝失败时由执行层用回退参数重试。
/// 水印图只有一帧，overlay 在它结束后一直沿用最后一帧（默认 eof_action=repeat），不必用 `-loop 1` 循环读图。
List<String> watermarkArgs({
  required String input,
  required String overlayPng,
  required String output,
  required H264Encoder encoder,
  required int seed,
  bool copyAudio = true,
  WatermarkStyle style = WatermarkStyle.legacy,
  VideoRate? rate,
  HdrTransfer? toSdr,
  bool exactHdrColor = false,
}) {
  final hdr = rate?.hdr;
  final (prepare, image) = _watermarkImageFor(hdr, exact: exactHdrColor);
  final mp4Like = const {'.mp4', '.mov', '.m4v'}.contains(p.extension(output).toLowerCase());
  return [
    '-y',
    '-loglevel',
    'error',
    '-i',
    input,
    '-i',
    overlayPng,
    '-filter_complex',
    '${_watermarkBaseFor(toSdr: toSdr, keep: hdr)};$prepare${_overlayChain(style, image)}'
        '${watermarkOverlayFilter(PerCyclePosition(seed), style: style, tenBit: hdr != null)},'
        'format=${rate?.pixelFormat ?? 'yuv420p'}[v]',
    '-map',
    '[v]',
    '-map',
    '0:a?',
    ...h264EncodeArgs(encoder, crf: 20, rate: rate),
    ...(copyAudio ? ['-c:a', 'copy'] : ['-c:a', 'aac', '-b:a', '192k']),
    if (mp4Like) ...['-movflags', '+faststart'],
    output,
  ];
}

/// 预览图的长边上限：按比例缩小后再叠水印，调样式时出图快；水印图按同样的比例缩小，和成片一致。
const int kWatermarkPreviewLongSide = 1280;

/// 预览第一步：在 [seconds] 处截一帧（还原显示比例、长边缩到 [kWatermarkPreviewLongSide] 以内、偶数宽高），输出 PNG。
/// 之后调样式只在这张图上叠水印，不再读视频。缩放按底图自己的比例来，不依赖探测到的宽高（探测不准时画面也不会变形）。
///
/// [fullSize] 为 true 时不缩小（“看原大小”用）：截出来和成片一样大。
/// [toSdr]：原片是 HDR 时先转成普通画面（预览图是普通图片，不转会发灰）。
List<String> watermarkPreviewFrameArgs({
  required String input,
  required String output,
  required double seconds,
  bool fullSize = false,
  HdrTransfer? toSdr,
}) {
  const l = kWatermarkPreviewLongSide;
  // 小预览图先缩再转换，省时间（“看原大小”要原尺寸，不缩）。
  final base = _watermarkBaseFor(toSdr: toSdr, shrink: toSdr != null && !fullSize ? '${hdrShrinkFilter(l, l)},' : '');
  return [
    '-y',
    '-loglevel',
    'error',
    '-ss',
    seconds.toStringAsFixed(3),
    '-i',
    input,
    '-filter_complex',
    fullSize
        ? '$base;[base]null[v]'
        : "$base;[base]scale=w='if(gte(iw,ih),min(iw,$l),-2)':h='if(gte(iw,ih),-2,min(ih,$l))',setsar=1[v]",
    '-map',
    '[v]',
    '-frames:v',
    '1',
    output,
  ];
}

/// 从 PNG 文件头读宽高（预览底图实际多大，水印图就按多大画）。不是 PNG 时返回 null。
(int, int)? pngSize(List<int> bytes) {
  const signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  if (bytes.length < 24) return null;
  for (var i = 0; i < 8; i++) {
    if (bytes[i] != signature[i]) return null;
  }
  int be(int at) => (bytes[at] << 24) | (bytes[at + 1] << 16) | (bytes[at + 2] << 8) | bytes[at + 3];
  final w = be(16), h = be(20);
  return w > 0 && h > 0 ? (w, h) : null;
}

/// “看原大小”时从整幅画面里裁出来的一块。
typedef WatermarkCrop = ({int width, int height, int x, int y});

/// “看原大小”裁哪一块：大小是预览框的实际像素（画面比它小就取整幅），位置对着水印——
/// 随机：以水印中心为中心；固定：贴着水印所在的那个边角；平铺：画面正中。都不超出画面。
/// [x]、[y] 是“随机”位置用的 0~1 随机数，和 [watermarkPreviewArgs] 的一致。
WatermarkCrop watermarkZoomCrop({
  required WatermarkStyle style,
  required int frameWidth,
  required int frameHeight,
  required int viewWidth,
  required int viewHeight,
  required double x,
  required double y,
}) {
  final w = math.max(1, math.min(viewWidth, frameWidth)), h = math.max(1, math.min(viewHeight, frameHeight));
  final (double cx, double cy) = switch (style.placement) {
    WatermarkPlacement.tile => (frameWidth / 2, frameHeight / 2),
    WatermarkPlacement.roam => (frameWidth / 4 + x * frameWidth / 2, frameHeight / 4 + y * frameHeight / 2),
    WatermarkPlacement.fixed => (
      [w / 2, frameWidth / 2, frameWidth - w / 2][style.anchor.column],
      [h / 2, frameHeight / 2, frameHeight - h / 2][style.anchor.row],
    ),
  };
  return (
    width: w,
    height: h,
    x: (cx - w / 2).round().clamp(0, frameWidth - w),
    y: (cy - h / 2).round().clamp(0, frameHeight - h),
  );
}

/// 预览第二步：把水印图叠到截好的那一帧上。[x]、[y] 是“随机”位置时用的 0~1 随机数。
/// [crop] 不为空时叠完再裁出那一块（“看原大小”）。
List<String> watermarkPreviewArgs({
  required String frame,
  required String overlayPng,
  required String output,
  required double x,
  required double y,
  WatermarkStyle style = WatermarkStyle.legacy,
  WatermarkCrop? crop,
}) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  frame,
  '-i',
  overlayPng,
  '-filter_complex',
  // 预览的水印图就是按这张底图的尺寸画的，平铺也不用再对齐。
  '[0:v][1:v]${watermarkOverlayFilter(FixedPosition(x, y), timed: false, style: style)}'
      '${crop == null ? '' : ',crop=${crop.width}:${crop.height}:${crop.x}:${crop.y}'}[v]',
  '-map',
  '[v]',
  '-frames:v',
  '1',
  output,
];

/// 输出扩展名：mp4 / mov / mkv 保留原格式，其他（avi、wmv、rmvb 等）一律输出 mp4，
/// 因为这些容器装不下 H.264 或 FFmpeg 不能写入（4.0 照搬原扩展名，遇到 rmvb 会失败）。
String watermarkOutputExtension(String input) {
  final ext = p.extension(input).toLowerCase();
  return const {'.mp4', '.mov', '.mkv'}.contains(ext) ? ext : '.mp4';
}

String _stamp(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 单个视频：`桌面/采访_水印_20261129_183005.mp4`（与 4.0 相同）。
String watermarkSingleName(String input, DateTime now) =>
    '${p.basenameWithoutExtension(input)}_水印_${_stamp(now)}${watermarkOutputExtension(input)}';

/// 多个视频的输出目录：`水印视频_20261129_183005`（与 4.0 相同）。
String watermarkBatchFolder(DateTime now) => '水印视频_${_stamp(now)}';

/// 多个视频时每个文件的名字（不含扩展名）：`采访_水印`。
String watermarkBatchBaseName(String input) => '${p.basenameWithoutExtension(input)}_水印';

/// 4.0 的文件大小显示：`12.34 MB`。
String formatFileSize(int bytes) {
  var size = bytes.toDouble();
  for (final unit in ['B', 'KB', 'MB', 'GB']) {
    if (size < 1024) return '${size.toStringAsFixed(2)} $unit';
    size /= 1024;
  }
  return '${size.toStringAsFixed(2)} TB';
}

import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../gaihua/gaihua.dart';
import '../media_formats.dart';

/// 转换：拖进来的文件按类型分开，每种类型有自己能做的转换。
/// 视频（转格式、改尺寸、做 GIF）沿用改画的规则，音频（转格式）沿用觅音的规则，这里是分类、图片和 PDF 的规则。

/// 拖进来的文件属于哪一类。
enum ConvertKind {
  video('视频', '个'),
  audio('音频', '个'),
  image('图片', '张'),
  pdf('PDF', '个');

  const ConvertKind(this.label, this.unit);
  final String label;

  /// 量词：3 个视频、12 张图片。
  final String unit;
}

/// 能读的图片格式。HEIC / HEIF 是 iPhone 默认的照片格式，AVIF 是新一代的网络图片格式。
/// GIF 不在里面：动图不是一张图，按图片处理只会剩第一帧。
const Set<String> imageExtensions = {
  '.jpg', '.jpeg', '.png', '.webp', '.heic', '.heif', '.avif', '.bmp', '.tif', '.tiff', //
};

bool isImageFile(String path) => imageExtensions.contains(lowerExtension(path));

bool isPdfFile(String path) => lowerExtension(path) == '.pdf';

/// 文件属于哪一类；不支持的返回 null。
ConvertKind? convertKindOf(String path) {
  if (isGaihuaVideo(path)) return ConvertKind.video;
  if (isAudioFile(path)) return ConvertKind.audio;
  if (isImageFile(path)) return ConvertKind.image;
  if (isPdfFile(path)) return ConvertKind.pdf;
  return null;
}

/// 按类型分组，组内保持原来的顺序；不支持的文件不在结果里。
Map<ConvertKind, List<String>> groupByConvertKind(Iterable<String> paths) {
  final groups = <ConvertKind, List<String>>{};
  for (final path in paths) {
    final kind = convertKindOf(path);
    if (kind != null) (groups[kind] ??= []).add(path);
  }
  return {
    for (final k in ConvertKind.values)
      if (groups[k] != null) k: groups[k]!,
  };
}

// ---------------------------------------------------------------------------
// 图片
// ---------------------------------------------------------------------------

/// 图片能做的事（5.30.0 改版：拖进来点一下就开始，不用再选档位）：转格式、压小一点、做成图标、合成一个 PDF。
/// 原来的“改尺寸”并进了“压小一点”：图太大时先缩到 [imageCompressEdge]，再压画质。
enum ImageAction { format, compress, ico, pdf }

/// 图片的输出格式。[caption] 是“其他格式”小方块下面的两三个字。
enum ImageFormat {
  jpg('JPG', '.jpg', '哪里都能打开'),
  png('PNG', '.png', '保留透明'),
  webp('WebP', '.webp', '网页常用'),
  avif('AVIF', '.avif', '更小，新格式'),
  ico('ICO', '.ico', '图标');

  const ImageFormat(this.label, this.extension, this.caption);
  final String label;
  final String extension;
  final String caption;

  /// 这个扩展名的文件已经是这种格式（`.jpeg` 也是 JPG）。
  bool matches(String ext) => extension == ext || (this == jpg && ext == '.jpeg');
}

/// “其他格式”里给的格式（JPG 有自己的大按钮，ICO 是“做成图标”）。
const List<ImageFormat> imageOtherFormats = [ImageFormat.png, ImageFormat.webp, ImageFormat.avif];

/// “转成 JPG”实际存成什么：带透明背景的存 PNG（JPG 没有透明，透明的地方会变成白底），其余存 JPG。
ImageFormat imageTargetFormat(ImageFormat format, {required bool hasAlpha}) =>
    format == ImageFormat.jpg && hasAlpha ? ImageFormat.png : format;

/// “压小一点”时长边超过这么多就先缩小：够手机全屏、电脑上看，也够 A4 打印。
const int imageCompressEdge = 2560;

/// 图标里放哪几种尺寸：Windows 的文件图标、任务栏、网站标签页各取所需。原图没这么大的不放大。
List<int> icoSizesFor(int longEdge) {
  const all = [16, 32, 48, 64, 128, 256];
  final fit = all.where((s) => s <= longEdge).toList();
  return fit.isEmpty ? const [16] : fit;
}

/// 压缩的档位。[jpeg] 是 FFmpeg 的 `-q:v`（越小越清晰），[webp] 是 libwebp 的质量（越大越清晰），
/// [avif] 是 libaom 的 `-crf`（越小越清晰）。“压小一点”用 [balanced]，合成 PDF 用 [high]。
enum ImageQuality {
  high(3, 90, 24),
  balanced(6, 80, 32);

  const ImageQuality(this.jpeg, this.webp, this.avif);
  final int jpeg;
  final int webp;
  final int avif;
}

/// 压缩用什么格式存：PNG 是无损格式，压不小，照片存成 JPG；带透明的存成 WebP（JPG 没有透明）；WebP、AVIF 保持原样。
ImageFormat imageCompressFormat(String input, {required bool hasAlpha}) {
  final ext = lowerExtension(input);
  if (ext == '.avif') return ImageFormat.avif;
  if (ext == '.webp' || hasAlpha) return ImageFormat.webp;
  return ImageFormat.jpg;
}

/// 图片转换的 FFmpeg 参数（不含 `ffmpeg` 本身）。
///
/// - [tileGrid]：HEIC / AVIF 大图在文件里是切成小块存的，要让 FFmpeg 先拼起来（`[0:g:n]`，[tileGrid] 是第几组）。
/// - 手机竖拍的照片（EXIF 方向、HEIC 的旋转）由 FFmpeg 自动转正。
/// - [displayP3]：iPhone 照片、Mac 截图是 Display P3 色域。FFmpeg 不会把色彩配置带到成品里，直接转颜色会变淡，
///   所以先换算成通用的 sRGB。
/// - [hasAlpha]：带透明的图存 JPG 时垫白底（FFmpeg 默认垫黑底）。
/// - [maxEdge]：长边缩到多少，原图更小时不放大。
/// - [quality]：压缩档位；不传按最高质量存。
/// - [iconSizes]：存 ICO 时放进去的尺寸（见 [icoSizesFor]）。不是正方形的图按比例缩进正方形，四周透明。
/// - AVIF 存 4:4:4（4:2:0 遇到单数宽高会被裁掉一像素，文字边缘也更清楚）；带透明时，透明度单独存成第二路画面（AVIF 的规矩）。
/// - 成品不带拍摄位置等信息（`sidedata=mode=delete`、`-map_metadata -1`）：PNG 否则会把 GPS 一起写进去。
List<String> imageArgs({
  required String input,
  required String output,
  required ImageFormat format,
  int? tileGrid,
  bool hasAlpha = false,
  bool displayP3 = false,
  int? maxEdge,
  ImageQuality? quality,
  List<int> iconSizes = const [16, 32, 48, 64, 128, 256],
}) {
  final ico = format == ImageFormat.ico;
  final keepAlpha = ico || (hasAlpha && format != ImageFormat.jpg);
  final rgb = keepAlpha ? 'rgba' : 'rgb24';
  final chain = <String>[
    if (displayP3) ...[
      keepAlpha ? 'format=gbrap' : 'format=gbrp',
      'zscale=primariesin=smpte432:transferin=iec61966-2-1:matrixin=gbr:rangein=full'
          ':primaries=bt709:transfer=iec61966-2-1:matrix=gbr:range=full',
    ],
    if (maxEdge != null)
      "scale='min(iw,$maxEdge)':'min(ih,$maxEdge)':force_original_aspect_ratio=decrease:flags=lanczos",
    'sidedata=mode=delete',
    'format=$rgb',
  ].join(',');
  final source = tileGrid == null ? '[0:v:0]' : '[0:g:$tileGrid]';
  final String graph;
  final List<String> maps;
  if (ico) {
    // 先缩进最大那个尺寸的透明正方形，再分几路缩到各个尺寸。
    final big = iconSizes.reduce((a, b) => a > b ? a : b);
    final n = iconSizes.length;
    graph =
        '$source$chain,scale=$big:$big:force_original_aspect_ratio=decrease:flags=lanczos,'
        'pad=$big:$big:(ow-iw)/2:(oh-ih)/2:color=black@0,split=$n${[for (var i = 0; i < n; i++) '[s$i]'].join()};'
        '${[for (final (i, s) in iconSizes.indexed) '[s$i]scale=$s:$s:flags=lanczos[o$i]'].join(';')}';
    maps = [
      for (var i = 0; i < n; i++) ...['-map', '[o$i]'],
    ];
  } else {
    final avifAlpha = format == ImageFormat.avif && keepAlpha;
    final tail = format == ImageFormat.avif
        ? (avifAlpha ? ',format=yuva444p,split[c][a];[c]format=yuv444p[o];[a]alphaextract[al]' : ',format=yuv444p[o]')
        : '[o]';
    graph = hasAlpha && !keepAlpha
        // 先铺一张同样大小的白底，再把图叠上去。
        ? '${source}format=rgba,split[fg][ref];[ref]drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:replace=1[bg];'
              '[bg][fg]overlay=format=auto,$chain$tail'
        : '$source$chain$tail';
    maps = [
      '-map',
      '[o]',
      if (avifAlpha) ...['-map', '[al]'],
    ];
  }
  return [
    '-y', '-i', input, '-filter_complex', graph, ...maps, '-map_metadata', '-1', '-frames:v', '1', //
    ...switch (format) {
      ImageFormat.jpg => ['-c:v', 'mjpeg', '-q:v', '${quality?.jpeg ?? 2}', '-pix_fmt', 'yuvj420p', '-update', '1'],
      ImageFormat.png => ['-c:v', 'png', '-pred', 'mixed', '-update', '1'],
      ImageFormat.webp => ['-c:v', 'libwebp', '-quality', '${quality?.webp ?? 92}', '-compression_level', '6'],
      ImageFormat.avif => [
        '-c:v',
        'libaom-av1',
        '-still-picture',
        '1',
        '-crf',
        '${quality?.avif ?? 20}',
        '-cpu-used',
        '6',
      ],
      ImageFormat.ico => ['-c:v', 'png', '-f', 'ico'],
    },
    output,
  ];
}

/// 桌面上的输出目录名：`非丨图片_20261129_183005`。
String imageFolderName(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '非丨图片_${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 成品的文件名：转格式、做图标 `名字.jpg` / `名字.ico`，压小 `名字_压缩.jpg`；重名时加 `_1`、`_2`。
/// [taken] 判断某个路径是否已被占用（原图自己也算，免得 `a.jpg` 压缩后盖掉原图）。
String imageOutputPath(
  String input,
  String folder, {
  required ImageAction action,
  required ImageFormat format,
  required bool Function(String) taken,
}) {
  final stem = p.basenameWithoutExtension(input);
  final base = action == ImageAction.compress ? '${stem}_压缩' : stem;
  var candidate = p.join(folder, '$base${format.extension}');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i${format.extension}');
  }
  return candidate;
}

// ---------------------------------------------------------------------------
// PDF
// ---------------------------------------------------------------------------

/// PDF 能做的事。
enum PdfAction {
  toJpg('JPG', '每页一张图片', '体积小，发平台'),
  toPng('PNG', '每页一张图片', '无损，文字更清楚'),
  split('拆成单页', '每页一个 PDF', '只要其中几页时用'),
  merge('合并成一个', '按文件名顺序接起来', '几份材料合成一份');

  const PdfAction(this.label, this.description, this.usage);
  final String label;
  final String description;
  final String usage;

  bool get toImage => this == toJpg || this == toPng;
}

/// 多个成品时的输出文件夹名：`非丨PDF_20261211_233005`。
String pdfFolderName(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '非丨PDF_${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 页码后缀：`_第03页`。位数跟着总页数走（至少两位），在访达里按名字排就是页码顺序。只有一页时不加。
String pdfPageSuffix(int page, int total) {
  if (total <= 1) return '';
  final digits = total.toString().length < 2 ? 2 : total.toString().length;
  return '_第${page.toString().padLeft(digits, '0')}页';
}

/// 成品路径：`文件夹/名字后缀.扩展名`；重名（或者会盖掉原文件）时加 `_1`、`_2`。
String pdfOutputPath(
  String input,
  String folder, {
  String suffix = '',
  required String extension,
  required bool Function(String) taken,
}) {
  final base = '${p.basenameWithoutExtension(input)}$suffix';
  var candidate = p.join(folder, '$base$extension');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i$extension');
  }
  return candidate;
}

/// PDF 页面转图片时的清晰度：200 DPI，A4 一页是 1654×2339，手机上放大看文字也清楚。
const int pdfRenderDpi = 200;

/// 页面转成图片的像素尺寸。PDF 的长度单位是“点”（1/72 英寸）。
/// 特别大的页面（海报、图纸）长边不超过 [maxEdge]，免得一页就是几亿像素。
(int, int) pdfRenderSize(double widthPt, double heightPt, {int dpi = pdfRenderDpi, int maxEdge = 6000}) {
  var scale = dpi / 72;
  final long = widthPt > heightPt ? widthPt : heightPt;
  if (long * scale > maxEdge) scale = maxEdge / long;
  int px(double v) => (v * scale).round().clamp(1, maxEdge);
  return (px(widthPt), px(heightPt));
}

/// 图片合成 PDF 时每张图先缩到的长边：够 A4 打印（约 220 DPI），文件不会大到发不出去。
const int pdfImageMaxEdge = 2560;

/// 图片放进 PDF 时那一页的大小（点）：和图片同比例，长边等于 A4 的长边（842 点），图片铺满整页、不留白边。
(double, double) pdfPageSizeForImage(int width, int height) {
  const long = 842.0;
  if (width <= 0 || height <= 0) return (595, long);
  return width >= height ? (long, long * height / width) : (long * width / height, long);
}

// ---------------------------------------------------------------------------
// 色彩配置（ICC）
// ---------------------------------------------------------------------------

/// 从文件开头的字节里找出内嵌的色彩配置（ICC）。
///
/// JPG、HEIC、WebP、TIFF 里是原样存的，找到配置文件头里的 `acsp` 标记就能定位；
/// PNG 里是压缩过的（`iCCP` 块），要用 [inflate] 解压（核心层不碰系统库，由调用方传入 zlib 解压）。
Uint8List? findIccProfile(Uint8List head, {Uint8List Function(Uint8List)? inflate}) {
  int u32(int at) => (head[at] << 24) | (head[at + 1] << 16) | (head[at + 2] << 8) | head[at + 3];
  const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  var isPng = head.length > 16;
  for (var i = 0; isPng && i < png.length; i++) {
    isPng = head[i] == png[i];
  }
  if (isPng) {
    if (inflate == null) return null;
    for (var at = 8; at + 12 <= head.length;) {
      final length = u32(at);
      final type = String.fromCharCodes(head, at + 4, at + 8);
      final data = at + 8;
      if (type == 'IDAT' || type == 'IEND') return null;
      if (type == 'iCCP') {
        if (data + length > head.length) return null;
        // 名字（以 0 结尾）+ 压缩方式（1 字节）+ zlib 数据。
        var zero = data;
        while (zero < data + length && head[zero] != 0) {
          zero++;
        }
        if (zero + 2 > data + length) return null;
        try {
          return inflate(Uint8List.sublistView(head, zero + 2, data + length));
        } catch (_) {
          return null;
        }
      }
      at = data + length + 4;
    }
    return null;
  }
  // 配置文件的第 36~39 字节是 'acsp'，开头 4 字节是整个配置的长度。
  for (var i = 36; i + 4 <= head.length; i++) {
    if (head[i] == 0x61 && head[i + 1] == 0x63 && head[i + 2] == 0x73 && head[i + 3] == 0x70) {
      final start = i - 36;
      final size = u32(start);
      if (size < 132 || start + size > head.length) continue;
      return Uint8List.sublistView(head, start, start + size);
    }
  }
  return null;
}

/// 这份色彩配置是不是 Display P3 这一类的广色域（iPhone 照片、Mac 屏幕）。
///
/// 不看名字，看红、绿两个基色的坐标：P3 的红 X≈0.515、绿 X≈0.292，sRGB 是 0.436、0.385。
/// Mac 截图带的是屏幕自己的配置（名字叫 Color LCD 之类），基色和 P3 基本一样，也算。
bool iccIsDisplayP3(Uint8List icc) {
  if (icc.length < 132) return false;
  int u32(int at) => (icc[at] << 24) | (icc[at + 1] << 16) | (icc[at + 2] << 8) | icc[at + 3];
  double fixed(int at) => u32(at).toSigned(32) / 65536;
  final count = u32(128);
  double? redX, greenX;
  for (var i = 0; i < count; i++) {
    final entry = 132 + i * 12;
    if (entry + 12 > icc.length) break;
    final tag = String.fromCharCodes(icc, entry, entry + 4);
    if (tag != 'rXYZ' && tag != 'gXYZ') continue;
    final at = u32(entry + 4);
    if (at + 20 > icc.length) continue;
    // 'XYZ ' + 4 个保留字节 + X、Y、Z。
    final x = fixed(at + 8);
    if (tag == 'rXYZ') redX = x;
    if (tag == 'gXYZ') greenX = x;
  }
  if (redX == null || greenX == null) return false;
  return (redX - 0.515).abs() < 0.02 && (greenX - 0.292).abs() < 0.02;
}

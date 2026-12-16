import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../theme.dart';

/// 把水印文字画成透明 PNG，交给 FFmpeg 叠加。
///
/// 颜色、不透明度、大小、倾斜、加粗、描边 / 阴影都按 [WatermarkStyle] 画；“平铺”画成和画面一样大的一整张。
/// 字号随画面大小变化（见 core 的 `watermarkStyledFontSize`）。
/// 字体用系统中文字体（Windows 微软雅黑、macOS 苹方），4.0 在 Mac 上找不到微软雅黑只能画出很小的默认字体。
class WatermarkRenderer {
  WatermarkRenderer({Directory? cacheDir})
    : cacheDir = cacheDir ?? Directory(p.join(Directory.systemTemp.path, 'feijian_watermark'));

  final Directory cacheDir;

  /// 画法改了就加 1，旧的缓存图不再被用到。
  static const _styleVersion = 3;

  /// 缓存图留多久：调样式时每个档位都会留一张图，隔天的清掉。排队中的任务还要用图，所以不删当天的。
  static const _keep = Duration(hours: 24);

  /// 同一文字、同一尺寸、同一样式的并发请求共用一次绘制。
  final Map<String, Future<String>> _pending = {};

  /// 上次清缓存的时间和进行中的那一次：清完之前不查缓存，免得刚拿到的旧图被清掉。
  DateTime? _prunedAt;
  Future<void>? _pruning;

  /// 为 [width]×[height] 的画面生成水印图，返回 PNG 路径。同样的文字、尺寸和样式复用同一张图。
  ///
  /// 预览图是缩小过的：[sourceWidth]、[sourceHeight] 传成片的尺寸，字号先按成片算、再乘缩小的比例，
  /// 预览里水印占画面的比例才和成片一样（各自算的话，缩小的预览会先碰到最小字号）。
  /// 单个水印：文字太长、放得太大、倾斜后比画面还宽或还高时缩小字号，保证整块水印放得进画面（最多占 90%）。
  Future<String> overlayFor(
    String text,
    int width,
    int height,
    WatermarkStyle style, {
    int? sourceWidth,
    int? sourceHeight,
    String? image,
  }) {
    final srcW = sourceWidth ?? width, srcH = sourceHeight ?? height;
    final ratio = math.sqrt((width * height) / math.max(1, srcW * srcH));
    if (image != null) return _imageOverlay(image, width, height, srcW, srcH, ratio, style);
    final size = watermarkStyledFontSize(style, srcW, srcH, text) * ratio;
    final maxWidth = math.max(1.0, width * 0.9), maxHeight = math.max(1.0, height * 0.9);
    // 平铺的图和画面一样大，换一个画面尺寸就是另一张图。
    final frame = style.tiled ? '${width}x$height' : '${maxWidth.round()}x${maxHeight.round()}';
    final key = 'wm_v${_styleVersion}_${_fnv1a64(text)}_${(size * 10).round()}_${frame}_${style.imageKey}';
    return _pending[key] ??= _create(key, text, size, maxWidth, maxHeight, width, height, style).whenComplete(() {
      // 不能写成 `=> remove(...)`：remove 返回的就是这个 Future 本身，whenComplete 会一直等它自己。
      _pending.remove(key);
    });
  }

  /// 图片水印（logo）：按 core 的 `watermarkImageSize` 定大小，透明度、倾斜、平铺和文字一样；颜色、加粗、边缘用不上。
  /// 缓存按图片的路径、大小和修改时间认：同一个路径换了一张图会重新画。
  Future<String> _imageOverlay(
    String image,
    int width,
    int height,
    int srcW,
    int srcH,
    double ratio,
    WatermarkStyle style,
  ) async {
    final FileStat stat;
    try {
      stat = await File(image).stat();
    } catch (_) {
      throw StateError('水印图片打不开');
    }
    if (stat.type != FileSystemEntityType.file) throw StateError('水印图片找不到了，请重新选一张');
    final maxWidth = math.max(1.0, width * 0.9), maxHeight = math.max(1.0, height * 0.9);
    final frame = style.tiled ? '${width}x$height' : '${maxWidth.round()}x${maxHeight.round()}';
    final source = _fnv1a64('$image|${stat.size}|${stat.modified.microsecondsSinceEpoch}');
    // 样式里只有透明度、大小、倾斜、平铺和疏密影响图片水印；成片尺寸和缩小比例决定画多大。
    final look =
        '${(style.opacity * 100).round()}_${(style.scale * 100).round()}_${(style.angle * 10).round()}'
        '_${style.tiled ? 'tile_${style.density.name}' : 'one'}';
    final key = 'wm_v${_styleVersion}_img_${source}_${srcW}x${srcH}_${(ratio * 1000).round()}_${frame}_$look';
    return _pending[key] ??=
        _cached(key, () async {
          final picture = await _decode(image);
          try {
            final (w, h) = watermarkImageSize(style, srcW, srcH, picture.width, picture.height);
            _Stamp make(double scale) => _ImageStamp(picture, w * ratio * scale, h * ratio * scale);
            return style.tiled
                ? await _renderTile(make(1), width, height, style)
                : await _renderOne(make, 1, maxWidth, maxHeight, style);
          } finally {
            picture.dispose();
          }
        }).whenComplete(() {
          _pending.remove(key);
        });
  }

  /// 图片文件最大多少字节、最多多少像素：再大的不收，免得一张图占掉几个 G 的内存。
  static const _maxImageBytes = 40 * 1024 * 1024, _maxImagePixels = 50 * 1000 * 1000;

  /// 选图的时候先看一眼这张图能不能用，返回要告诉用户的话；能用返回 null。
  static Future<String?> checkImage(String path) async {
    try {
      (await _decode(path)).dispose();
      return null;
    } on StateError catch (e) {
      return e.message;
    }
  }

  /// 读图片；长边超过 4096 的解码时就缩小。
  static Future<ui.Image> _decode(String path) async {
    final file = File(path);
    final int length;
    try {
      length = await file.length();
    } catch (_) {
      throw StateError('水印图片找不到了，请重新选一张');
    }
    if (length > _maxImageBytes) throw StateError('这张图片太大了（超过 40 MB），换一张小一点的');
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(await file.readAsBytes());
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width * descriptor.height > _maxImagePixels) throw StateError('这张图片太大了（超过 5000 万像素），换一张小一点的');
      final longest = math.max(descriptor.width, descriptor.height);
      final k = longest > 4096 ? 4096 / longest : 1.0;
      final codec = await descriptor.instantiateCodec(
        targetWidth: k < 1 ? math.max(1, (descriptor.width * k).round()) : null,
        targetHeight: k < 1 ? math.max(1, (descriptor.height * k).round()) : null,
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } on StateError {
      rethrow;
    } catch (_) {
      throw StateError('这张图片打不开，换一张 PNG 或 JPG 试试');
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<String> _create(
    String key,
    String text,
    double size,
    double maxWidth,
    double maxHeight,
    int width,
    int height,
    WatermarkStyle style,
  ) => _cached(
    key,
    () => style.tiled
        ? renderTilePng(text, size, width, height, style)
        : renderPng(text, size, maxWidth: maxWidth, maxHeight: maxHeight, style: style),
  );

  /// 有现成的缓存图就用，没有就画（[render]）一张存下来。
  Future<String> _cached(String key, Future<List<int>> Function() render) async {
    await cacheDir.create(recursive: true);
    await _pruneIfDue();
    final file = File(p.join(cacheDir.path, '$key.png'));
    if (await file.exists() && await file.length() > 0) {
      // 用到了就算新的：排队中的任务还指着它，隔天清缓存时不能删。
      try {
        await file.setLastModified(DateTime.now());
      } catch (_) {}
      return file.path;
    }
    final bytes = await render();
    // 先写临时文件再改名：写到一半被打断时不会留下一张坏图，以后一直命中它。
    final tmp = File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
    return file.path;
  }

  /// 每天第一次用之前清一遍隔天的缓存图（只看这一层，不动 preview 子目录）。
  /// 一定在查缓存之前做完：这一次要用的图要么是清完以后拿到的，要么刚被标成新的，不会被删。
  Future<void> _pruneIfDue() {
    final last = _prunedAt;
    if (_pruning == null && last != null && DateTime.now().difference(last) < _keep) return Future.value();
    return _pruning ??= _prune().whenComplete(() {
      _prunedAt = DateTime.now();
      _pruning = null;
    });
  }

  Future<void> _prune() async {
    final limit = DateTime.now().subtract(_keep);
    final List<FileSystemEntity> entries;
    try {
      entries = await cacheDir.list().toList();
    } catch (_) {
      return;
    }
    for (final e in entries) {
      if (e is! File || !p.basename(e.path).startsWith('wm_')) continue;
      // 一张删不掉（正被占用）不耽误删别的。
      try {
        if ((await e.stat()).modified.isBefore(limit)) await e.delete();
      } catch (_) {}
    }
  }

  /// 64 位 FNV-1a：缓存文件名要在每次启动时都一样，`String.hashCode` 不保证。
  static String _fnv1a64(String text) {
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final mask = (BigInt.one << 64) - BigInt.one;
    for (final b in utf8.encode(text)) {
      hash = ((hash ^ BigInt.from(b)) * prime) & mask;
    }
    return hash.toRadixString(16);
  }

  /// 边缘用的对比色：浅色字配黑，深色字配白。
  static Color _contrast(int rgb) {
    final r = (rgb >> 16) & 0xFF, g = (rgb >> 8) & 0xFF, b = rgb & 0xFF;
    return (0.299 * r + 0.587 * g + 0.114 * b) >= 140 ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
  }

  /// 一份文字：描边（可选）+ 填充。先按不透明画，整体的透明度由调用方用图层统一加，描边和填充重叠处才不会更深。
  static ({TextPainter fill, TextPainter? stroke, double pad}) _glyphs(String text, double size, WatermarkStyle style) {
    final edgeColor = _contrast(style.color);
    TextStyle base({Paint? foreground, Color? color, List<Shadow>? shadows}) => TextStyle(
      fontSize: size,
      color: color,
      foreground: foreground,
      shadows: shadows,
      fontWeight: style.bold ? FontWeight.w700 : FontWeight.w400,
      fontFamily: platformFontFamily,
      fontFamilyFallback: const ['PingFang SC', 'Microsoft YaHei', 'Noto Sans CJK SC'],
    );
    TextPainter layout(TextStyle s) => TextPainter(
      text: TextSpan(text: text, style: s),
      textDirection: TextDirection.ltr,
    )..layout();

    // 都按字号的比例来，不设像素下限：缩小的预览和成片才成比例。
    final blur = size * 0.14, drop = size * 0.05, strokeWidth = size * 0.12;
    final fill = layout(
      base(
        color: Color(0xFF000000 | style.color),
        shadows: style.edge == WatermarkEdge.shadow
            ? [Shadow(color: edgeColor.withValues(alpha: 0.75), blurRadius: blur, offset: Offset(0, drop))]
            : null,
      ),
    );
    final stroke = style.edge == WatermarkEdge.outline
        ? layout(
            base(
              foreground: Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = strokeWidth
                ..strokeJoin = StrokeJoin.round
                ..color = edgeColor,
            ),
          )
        : null;
    // 留边：抗锯齿的字边、描边的一半、阴影的模糊和下移都不能被裁掉。
    final pad = switch (style.edge) {
      WatermarkEdge.none => 2.0,
      WatermarkEdge.outline => 2.0 + strokeWidth / 2,
      WatermarkEdge.shadow => 2.0 + blur * 2 + drop,
    };
    return (fill: fill, stroke: stroke, pad: pad);
  }

  /// 一张图最多多少像素（约 8K 画面）：再大就不画了，免得一次占掉几个 G 的内存。
  static const _maxPixels = 7680 * 4320 + 1;

  static Future<List<int>> _encode(ui.PictureRecorder recorder, int width, int height) async {
    final picture = recorder.endRecording();
    ui.Image? image;
    try {
      if (width * height > _maxPixels) throw StateError('画面太大，水印图生成失败');
      image = await picture.toImage(width, height);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) throw StateError('水印图生成失败');
      return bytes.buffer.asUint8List();
    } finally {
      image?.dispose();
      picture.dispose();
    }
  }

  static Paint _alpha(WatermarkStyle style) => Paint()..color = Color.fromRGBO(0, 0, 0, style.opacity);

  /// 单个水印：一块刚好装下倾斜文字的透明图。
  static Future<List<int>> renderPng(
    String text,
    double fontSize, {
    double? maxWidth,
    double? maxHeight,
    WatermarkStyle style = const WatermarkStyle(),
  }) => _renderOne((size) => _TextStamp(text, size, style), fontSize, maxWidth, maxHeight, style);

  /// 单个水印，文字和图片共用：[make] 按给的大小（文字是字号，图片是缩放比例）做出一枚“印章”。
  static Future<List<int>> _renderOne(
    _Stamp Function(double size) make,
    double size,
    double? maxWidth,
    double? maxHeight,
    WatermarkStyle style,
  ) async {
    final angle = -style.angle * math.pi / 180; // 画布 y 轴朝下，负角度为逆时针
    (double, double) box(_Stamp s) {
      final w = s.width + s.pad * 2, h = s.height + s.pad * 2;
      return (
        (w * math.cos(angle)).abs() + (h * math.sin(angle)).abs(),
        (w * math.sin(angle)).abs() + (h * math.cos(angle)).abs(),
      );
    }

    var g = make(size);
    try {
      var (boxW, boxH) = box(g);
      // 太宽或太高（长文字、放大、倾斜得厉害）时按比例缩小，整块水印要放得进画面。
      final fit = math.min(
        maxWidth != null && boxW > maxWidth ? maxWidth / boxW : 1.0,
        maxHeight != null && boxH > maxHeight ? maxHeight / boxH : 1.0,
      );
      if (fit < 1) {
        final smaller = g.shrunk(size * fit);
        g.dispose();
        g = make(smaller);
        (boxW, boxH) = box(g);
      }
      final w = g.width, h = g.height;
      // 零宽文字（只有零宽空格）时至少 1×1；缩到最小字号还放不下（上万字）时图不超过画面，多出来的字裁掉。
      final imageW = math.max(1, math.min(boxW, maxWidth ?? boxW).ceil());
      final imageH = math.max(1, math.min(boxH, maxHeight ?? boxH).ceil());

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, imageW.toDouble(), imageH.toDouble()))
        ..saveLayer(null, _alpha(style))
        ..translate(imageW / 2, imageH / 2)
        ..rotate(angle)
        ..translate(-w / 2, -h / 2);
      g.paint(canvas, Offset.zero);
      canvas.restore();
      return await _encode(recorder, imageW, imageH);
    } finally {
      g.dispose();
    }
  }

  /// 平铺最多画多少个：字很小、画面很大时也不会画上万个把界面卡住。
  static const _maxTiles = 2500;

  /// 平铺：和画面一样大的一整张，文字按倾斜方向排成行，隔行错开半格。只画落在画面里的那些。
  static Future<List<int>> renderTilePng(String text, double fontSize, int width, int height, WatermarkStyle style) =>
      _renderTile(_TextStamp(text, math.max(1.0, fontSize), style, em: fontSize), width, height, style);

  /// 平铺，文字和图片共用。用完会把 [g] 释放掉。
  static Future<List<int>> _renderTile(_Stamp g, int width, int height, WatermarkStyle style) async {
    final imageW = math.max(1, width), imageH = math.max(1, height);
    try {
      final w = g.width, h = g.height;
      var stepX = math.max(4.0, w + g.em * style.density.gap);
      var stepY = math.max(4.0, h + g.em * style.density.gap * 0.8);
      // 画面里大约放得下多少个；太多就按比例拉开。
      final visible = imageW * imageH / (stepX * stepY);
      if (visible > _maxTiles) {
        final k = math.sqrt(visible / _maxTiles);
        stepX *= k;
        stepY *= k;
      }
      final angle = -style.angle * math.pi / 180;
      final cosA = math.cos(angle), sinA = math.sin(angle);
      // 旋转后要盖住整个画面：行、列各按对角线的一半铺，再多出半个字的余量。
      final half = math.sqrt(imageW * imageW + imageH * imageH) / 2;
      final cols = ((half + w / 2 + stepX / 2) / stepX).ceil(), rows = ((half + h / 2) / stepY).ceil();
      // 一个水印（连边缘）转起来最远伸出多少：中心离画面比这还远的就不画。
      final margin = math.sqrt(w * w + h * h) / 2 + g.pad;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, imageW.toDouble(), imageH.toDouble()))
        ..saveLayer(null, _alpha(style))
        ..translate(imageW / 2, imageH / 2)
        ..rotate(angle);
      if (w > 0) {
        for (var r = -rows; r <= rows; r++) {
          final shift = r.isOdd ? stepX / 2 : 0.0;
          for (var c = -cols; c <= cols; c++) {
            final cx = c * stepX + shift, cy = r * stepY;
            // 转到画面坐标（原点在画面中心）看在不在画面里。
            final sx = cx * cosA - cy * sinA, sy = cx * sinA + cy * cosA;
            if (sx.abs() > imageW / 2 + margin || sy.abs() > imageH / 2 + margin) continue;
            g.paint(canvas, Offset(cx - w / 2, cy - h / 2));
          }
        }
      }
      canvas.restore();
      return await _encode(recorder, imageW, imageH);
    } finally {
      g.dispose();
    }
  }
}

/// 一枚水印（一份文字或一张图）：知道自己多大、怎么画。单个和平铺都用它。
abstract class _Stamp {
  double get width;
  double get height;

  /// 四周要留的边（阴影、描边不能被裁掉）。
  double get pad;

  /// 平铺时的间距按它算：文字是字号，图片取短边的一半（扁长的图不小于长边的 1/8）。
  double get em;

  /// 放不下时缩到 [size]，返回实际能用的大小（文字的字号不小于 1）。
  double shrunk(double size);
  void paint(Canvas canvas, Offset at);
  void dispose();
}

class _TextStamp implements _Stamp {
  _TextStamp(String text, double size, WatermarkStyle style, {double? em})
    : em = em ?? size,
      _g = WatermarkRenderer._glyphs(text, size, style);

  /// 字号；缩得很小的预览里字号不到 1 像素时画的时候抬到 1，间距仍按原来的算。
  @override
  final double em;
  final ({TextPainter fill, TextPainter? stroke, double pad}) _g;

  @override
  double get width => _g.fill.width;
  @override
  double get height => _g.fill.height;
  @override
  double get pad => _g.pad;
  @override
  double shrunk(double size) => math.max(1.0, size);

  @override
  void paint(Canvas canvas, Offset at) {
    _g.stroke?.paint(canvas, at);
    _g.fill.paint(canvas, at);
  }

  @override
  void dispose() {
    _g.fill.dispose();
    _g.stroke?.dispose();
  }
}

/// 图片水印：把 [image] 画成 [width]×[height]。图片本身由调用方释放。
class _ImageStamp implements _Stamp {
  _ImageStamp(this.image, this.width, this.height);

  final ui.Image image;
  @override
  final double width;
  @override
  final double height;

  @override
  double get pad => 1;
  @override
  double get em => math.max(math.min(width, height) / 2, math.max(width, height) / 8);
  @override
  double shrunk(double size) => size;

  @override
  void paint(Canvas canvas, Offset at) => canvas.drawImageRect(
    image,
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    Rect.fromLTWH(at.dx, at.dy, width, height),
    Paint()..filterQuality = FilterQuality.high,
  );

  @override
  void dispose() {}
}

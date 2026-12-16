import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart' show pdfPageSizeForImage, pdfRenderDpi, pdfRenderSize;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdfrx_engine/pdfrx_engine.dart';

import 'file_ops.dart';

/// PDF 打不开、处理不了时给用户看的原因。
class PdfProblem implements Exception {
  const PdfProblem(this.message, {this.locked = false});

  final String message;

  /// 文件有打开密码。
  final bool locked;

  @override
  String toString() => message;
}

Future<void>? _init;

/// PDFium 只需要初始化一次。缓存目录放在系统临时目录里（默认会在用户主目录下建 `.pdfrx`）。
Future<void> _ensureInit() => _init ??= () {
  Pdfrx.pdfiumModulePath ??= bundledPdfiumPath(Platform.resolvedExecutable);
  return pdfrxInitialize(tmpPath: p.join(Directory.systemTemp.path, 'feijian_pdf'));
}();

/// Mac App 包里那份 PDFium 的位置；不在 App 包里运行（测试、命令行）或者找不到时返回 null，交给库自己找。
///
/// 构建时 PDFium 被打包成 `Contents/Frameworks/pdfium_dart.framework`，但 pdfium_dart 在 Flutter 的 macOS / iOS
/// 上默认认为 PDFium 已经由 pdfium_flutter 插件链接进进程，直接在进程里找符号——我们没用那个插件（用了会再带一份
/// PDFium），于是报 `symbol not found`。这里把打包好的那份的路径明确告诉它。
String? bundledPdfiumPath(String executable) {
  if (!Platform.isMacOS) return null;
  final path = p.normalize(p.join(p.dirname(executable), '..', 'Frameworks', 'pdfium_dart.framework', 'pdfium_dart'));
  return File(path).existsSync() ? path : null;
}

Future<PdfDocument> _open(String path) async {
  await _ensureInit();
  try {
    return await PdfDocument.openFile(path);
  } on PdfPasswordException {
    throw const PdfProblem('有打开密码，先去掉密码再试', locked: true);
  } on PdfException {
    throw const PdfProblem('不是有效的 PDF，或者文件已损坏');
  } on FileSystemException catch (e) {
    throw PdfProblem('读不了：${e.osError?.message ?? e.message}');
  }
}

/// 打开着的一个 PDF：读页数、把某一页转成图片、把某一页单独存成 PDF。用完要 [close]。
///
/// 用的是 PDFium（Chrome 里看 PDF 的那个库），通过 pdfrx_engine 调用；FFmpeg 不认识 PDF。
class PdfFile {
  PdfFile._(this.path, this._doc);

  final String path;
  final PdfDocument _doc;

  static Future<PdfFile> open(String path) async => PdfFile._(path, await _open(path));

  int get pageCount => _doc.pages.length;

  /// 第 [page] 页（从 1 数）转成图片，存到 [output]。[png] 为 false 时存 JPG。
  Future<void> renderPage(int page, String output, {required bool png, int dpi = pdfRenderDpi}) async {
    final pdfPage = _doc.pages[page - 1];
    final (w, h) = pdfRenderSize(pdfPage.width, pdfPage.height, dpi: dpi);
    final image = await pdfPage.render(fullWidth: w.toDouble(), fullHeight: h.toDouble());
    if (image == null) throw PdfProblem('第 $page 页转不了图片');
    final Uint8List pixels;
    final int width, height;
    try {
      width = image.width;
      height = image.height;
      pixels = Uint8List.fromList(image.pixels);
    } finally {
      image.dispose();
    }
    // 编码放到另一个线程，界面不卡。
    final bytes = await Isolate.run(() => _encode(pixels, width, height, png));
    await File(output).writeAsBytes(bytes, flush: true);
  }

  /// 第 [page] 页（从 1 数）单独存成一个 PDF。
  Future<void> extractPage(int page, String output) async {
    final single = await PdfDocument.createNew(sourceName: 'feijian-split-$page');
    try {
      single.pages = [_doc.pages[page - 1]];
      await File(output).writeAsBytes(await single.encodePdf(), flush: true);
    } finally {
      await single.dispose();
    }
  }

  /// 关掉文件。要等它真的关上：Windows 上文件还开着时，用户删不掉、挪不走原文件。
  Future<void> close() => _doc.dispose();

  /// [path] 有几页；打不开时抛 [PdfProblem]。
  static Future<int> countPages(String path) async {
    final file = await open(path);
    try {
      return file.pageCount;
    } finally {
      await file.close();
    }
  }

  /// 把 [inputs] 按顺序接成一个 PDF，返回总页数和真正存到的位置（[output] 被占了会加序号）。
  /// 任何一个打不开都整体失败（[PdfProblem] 里带文件名）。
  /// [cancelled] 返回 true 时停下、返回 null：每打开一份前、写文件前后都看一眼；先写临时文件，
  /// 没被停才改成 [output]，停了不留半成品。
  static Future<({int pages, String output})?> merge(
    List<String> inputs,
    String output, {
    bool Function()? cancelled,
  }) async {
    bool stop() => cancelled?.call() ?? false;
    final docs = <PdfDocument>[];
    PdfDocument? merged;
    try {
      for (final input in inputs) {
        if (stop()) return null;
        try {
          docs.add(await _open(input));
        } on PdfProblem catch (e) {
          throw PdfProblem('${p.basename(input)}：${e.message}', locked: e.locked);
        }
      }
      if (stop()) return null;
      merged = await PdfDocument.createNew(sourceName: 'feijian-merge');
      merged.pages = [for (final d in docs) ...d.pages];
      final count = merged.pages.length;
      final bytes = await merged.encodePdf();
      final saved = await _save(bytes, output, stop);
      return saved == null ? null : (pages: count, output: saved);
    } finally {
      await merged?.dispose();
      for (final d in docs) {
        await d.dispose();
      }
    }
  }

  /// 先写自己的临时文件再交出去；停了返回 null。只清自己写的那个，别的文件一概不动（复审 B06）。
  static Future<String?> _save(Uint8List bytes, String output, bool Function() stop) async {
    if (stop()) return null;
    final temp = writingPath(output);
    try {
      await File(temp).writeAsBytes(bytes, flush: true);
      if (stop()) {
        await deleteQuietly(temp);
        return null;
      }
    } catch (_) {
      await deleteQuietly(temp);
      rethrow;
    }
    return commitFile(temp, output);
  }

  /// 把一组 JPG 合成一个 PDF，每张一页、铺满整页。JPG 原样放进去，不再压一遍。
  /// 要先转正（PDF 不看照片里的方向标记）——调用方用 FFmpeg 转出来的 JPG 已经是正的。
  /// [cancelled] 同 [merge]：停了返回 null、不留半成品；做好了返回真正存到的位置。
  static Future<String?> fromJpegs(List<String> jpegs, String output, {bool Function()? cancelled}) async {
    bool stop() => cancelled?.call() ?? false;
    await _ensureInit();
    final docs = <PdfDocument>[];
    PdfDocument? out;
    try {
      for (final (i, path) in jpegs.indexed) {
        if (stop()) return null;
        final bytes = await File(path).readAsBytes();
        final info = img.JpegDecoder().startDecode(bytes);
        if (info == null) throw PdfProblem('${p.basename(path)} 不是有效的 JPG');
        final (w, h) = pdfPageSizeForImage(info.width, info.height);
        docs.add(await PdfDocument.createFromJpegData(bytes, width: w, height: h, sourceName: 'feijian-image-$i'));
      }
      if (stop()) return null;
      out = await PdfDocument.createNew(sourceName: 'feijian-images');
      out.pages = [for (final d in docs) ...d.pages];
      final bytes = await out.encodePdf();
      return await _save(bytes, output, stop);
    } finally {
      await out?.dispose();
      for (final d in docs) {
        await d.dispose();
      }
    }
  }
}

/// PDFium 给的是 BGRA 像素；页面底色是白的，透明通道没用，存成不带透明的图。
Uint8List _encode(Uint8List bgra, int width, int height, bool png) {
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: bgra.buffer,
    bytesOffset: bgra.offsetInBytes,
    numChannels: 4,
    order: img.ChannelOrder.bgra,
  ).convert(numChannels: 3);
  return png ? img.encodePng(image) : img.encodeJpg(image, quality: 90);
}

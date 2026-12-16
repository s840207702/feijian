import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/file_clipboard.dart';
import 'image_controller.dart';

/// 拖入的一个 PDF 和它的页数。
class PdfItem {
  const PdfItem(this.path, this.pages);
  final String path;
  final int pages;
}

/// 拖入 PDF 的检查结果：能处理的，和“跳过了哪些”之类的提示。
typedef PdfDrop = ({List<PdfItem> pdfs, List<String> notes});

/// 这一批做的是哪件事（决定完成后的提示怎么说）。
enum PdfJobKind { toImage, split, merge, fromImages }

/// 一批 PDF 处理完的结果。
class PdfResult {
  const PdfResult({
    required this.kind,
    required this.outputs,
    required this.errors,
    this.folder,
    this.cancelled = false,
    this.skipped = 0,
    this.pages = 0,
    this.copiedToClipboard = false,
  });

  final PdfJobKind kind;
  final List<String> outputs;

  /// 失败的文件（或某一页）和原因。
  final List<(String, String)> errors;

  /// 新建的输出文件夹；只有一个成品、直接放桌面时为 null。
  final String? folder;

  /// 中途点了停止（已经做完的成品留着）。
  final bool cancelled;

  /// 不用处理的个数：拆分时只有一页的 PDF。
  final int skipped;

  /// 合并、图片合成出来的 PDF 有几页。
  final int pages;

  /// 只有一个成品时，已复制到剪贴板。
  final bool copiedToClipboard;
}

/// PDF 的流程：数页数 → 转图片 / 拆成单页 / 合并，以及把图片合成 PDF。
///
/// PDF 不走 FFmpeg 的任务队列（FFmpeg 不认识 PDF），用 PDFium 一页一页做，进度直接报给顶部进度条；
/// 一次只做一批，[busy] 期间可以 [cancel]。文件名规则在 feijian_core 里。
class PdfConvertController extends ChangeNotifier {
  PdfConvertController(this.engine, {String Function()? outputBase, DateTime Function()? now, this.workDir})
    : _outputBase = outputBase ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now;

  final EngineService engine;
  final String Function() _outputBase;
  final DateTime Function() _now;

  /// 图片合成 PDF 时放中间文件的地方，默认系统临时目录。
  final Directory? workDir;

  bool _disposed = false;
  bool _inspecting = false;
  bool _busy = false;
  String _busyText = '';
  CancelToken? _cancel;

  /// 正在数拖进来的 PDF 有几页。
  bool get inspecting => _inspecting;

  /// 正在处理一批。
  bool get busy => _busy;

  /// 正在做什么，盖在海报上显示。
  String get busyText => _busyText;

  /// 停止：正在做的那一页做完就停，已经出来的成品留着。
  void cancel() => _cancel?.cancel();

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 数每个 PDF 的页数；有打开密码的、打不开的跳过并提示。
  Future<PdfDrop> inspect(List<String> files) async {
    _inspecting = true;
    _notify();
    try {
      final pdfs = <PdfItem>[];
      final locked = <String>[], bad = <String>[];
      for (final file in files) {
        if (_disposed) break;
        try {
          final pages = await PdfFile.countPages(file);
          if (pages > 0) {
            pdfs.add(PdfItem(file, pages));
          } else {
            bad.add(p.basename(file));
          }
        } on PdfProblem catch (e) {
          (e.locked ? locked : bad).add(p.basename(file));
        } catch (_) {
          bad.add(p.basename(file));
        }
      }
      String some(List<String> names) => '${names.take(3).join('、')}${names.length > 3 ? ' 等 ${names.length} 个' : ''}';
      return (
        pdfs: pdfs,
        notes: [if (locked.isNotEmpty) '${some(locked)}有打开密码，已跳过', if (bad.isNotEmpty) '${some(bad)}无法读取，已跳过'],
      );
    } finally {
      _inspecting = false;
      _notify();
    }
  }

  bool Function(String) _taken(Set<String> reserved) {
    final taken = outputTaken(engine.queue);
    return (c) => reserved.contains(p.normalize(c).toLowerCase()) || taken(c);
  }

  /// 开始处理。做完（或停止）才返回；一开始就做不了时返回原因，不调 [onDone]。
  Future<String?> run(List<PdfItem> pdfs, PdfAction action, {required void Function(PdfResult) onDone}) async {
    if (_busy) return '上一批 PDF 还在处理，请稍等';
    if (action == PdfAction.merge) return _merge(pdfs, onDone);
    final todo = action == PdfAction.split ? pdfs.where((f) => f.pages > 1).toList() : pdfs;
    if (todo.isEmpty) return action == PdfAction.split ? '这些 PDF 都只有一页，不用拆' : '没有可处理的 PDF';
    final total = todo.fold(0, (sum, f) => sum + f.pages);
    final base = _outputBase();
    final String folder;
    try {
      folder = total == 1 ? base : await createUniqueFolder(p.join(base, pdfFolderName(_now())));
    } on FileSystemException catch (e) {
      return '无法创建输出文件夹：${e.path ?? ''}\n${e.osError?.message ?? e.message}';
    }
    final what = action.toImage ? '正在转图片' : '正在拆分';
    final cancel = _start('$what…');
    final extension = switch (action) {
      PdfAction.toJpg => '.jpg',
      PdfAction.toPng => '.png',
      _ => '.pdf',
    };
    final reserved = <String>{};
    final taken = _taken(reserved);
    final outputs = <String>[];
    final errors = <(String, String)>[];
    var done = 0;
    var stopped = false;
    try {
      files:
      for (final pdf in todo) {
        if (cancel.isCancelled || _disposed) break;
        final name = p.basename(pdf.path);
        final PdfFile file;
        try {
          file = await PdfFile.open(pdf.path);
        } on PdfProblem catch (e) {
          errors.add((name, e.message));
          done += pdf.pages;
          continue;
        }
        try {
          for (var page = 1; page <= file.pageCount; page++) {
            if (cancel.isCancelled || _disposed) break files;
            AppProgress.set(done * 100 ~/ total, '$what ${done + 1}/$total');
            final out = pdfOutputPath(
              pdf.path,
              folder,
              suffix: pdfPageSuffix(page, file.pageCount),
              extension: extension,
              taken: taken,
            );
            reserved.add(p.normalize(out).toLowerCase());
            try {
              outputs.add(
                await writeOutput(
                  out,
                  (temp) => action.toImage
                      ? file.renderPage(page, temp, png: action == PdfAction.toPng)
                      : file.extractPage(page, temp),
                ),
              );
            } on FileSystemException catch (e) {
              // 写不进去（磁盘满、没权限）：后面的页也一样，不再继续。
              errors.add((name, '写不了文件：${e.osError?.message ?? e.message}'));
              stopped = true;
              break files;
            } catch (e) {
              errors.add((file.pageCount > 1 ? '$name 第 $page 页' : name, e is PdfProblem ? e.message : '$e'));
            }
            done++;
          }
        } finally {
          await file.close();
        }
      }
    } finally {
      _finish(outputs.length);
    }
    final onDesktop = folder == base;
    if (!onDesktop && outputs.isEmpty) await removeIfEmpty(folder);
    var copied = false;
    if (onDesktop && outputs.length == 1) copied = await FileClipboard.copyFile(outputs.single);
    if (_disposed) return null;
    onDone(
      PdfResult(
        kind: action.toImage ? PdfJobKind.toImage : PdfJobKind.split,
        outputs: outputs,
        errors: errors,
        folder: onDesktop ? null : folder,
        cancelled: cancel.isCancelled && !stopped,
        skipped: pdfs.length - todo.length,
        copiedToClipboard: copied,
      ),
    );
    return null;
  }

  Future<String?> _merge(List<PdfItem> pdfs, void Function(PdfResult) onDone) async {
    if (pdfs.length < 2) return '合并要拖进两个以上的 PDF';
    final base = _outputBase();
    var out = pdfOutputPath(pdfs.first.path, base, suffix: '_合并', extension: '.pdf', taken: _taken({}));
    final cancel = _start('正在合并…');
    AppProgress.set(0, '正在合并 ${pdfs.length} 个 PDF...');
    final errors = <(String, String)>[];
    var pages = 0;
    var stopped = false;
    try {
      // 点了停止就真停：不出文件、不放剪贴板、不报成功（审查 R13）。
      final n = await PdfFile.merge([for (final f in pdfs) f.path], out, cancelled: () => cancel.isCancelled);
      if (n == null) {
        stopped = true;
      } else {
        pages = n.pages;
        out = n.output;
      }
    } on PdfProblem catch (e) {
      errors.add(('合并', e.message));
    } on FileSystemException catch (e) {
      errors.add(('合并', '写不了文件：${e.osError?.message ?? e.message}'));
    } catch (e) {
      errors.add(('合并', '$e'));
    } finally {
      _finish(errors.isEmpty && !stopped ? 1 : 0);
    }
    final ok = errors.isEmpty && !stopped && !cancel.isCancelled;
    final copied = ok && await FileClipboard.copyFile(out);
    if (_disposed) return null;
    onDone(
      PdfResult(
        kind: PdfJobKind.merge,
        outputs: [if (ok) out],
        errors: errors,
        pages: ok ? pages : 0,
        cancelled: !ok && errors.isEmpty,
        copiedToClipboard: copied,
      ),
    );
    return null;
  }

  /// 把图片合成一个 PDF，每张一页，顺序就是 [images] 的顺序。
  ///
  /// 先用 FFmpeg 把每张图转成 JPG（顺便转正、换成 sRGB、去掉拍摄位置，长边不超过 [pdfImageMaxEdge]），再放进 PDF。
  Future<String?> fromImages(List<ImageItem> images, {required void Function(PdfResult) onDone}) async {
    if (_busy) return '上一批 PDF 还在处理，请稍等';
    final exec = engine.executor;
    if (exec == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (images.isEmpty) return '没有可处理的图片';
    final base = _outputBase();
    final cancel = _start('正在合成 PDF…');
    final errors = <(String, String)>[];
    final outputs = <String>[];
    var pages = 0;
    Directory? temp;
    try {
      final work = workDir ?? Directory.systemTemp;
      await work.create(recursive: true);
      temp = await work.createTemp('pdf_images_');
      final jpegs = List<String?>.filled(images.length, null);
      var next = 0, done = 0;
      Future<void> worker() async {
        while (next < images.length && !cancel.isCancelled && !_disposed) {
          final i = next++;
          final image = images[i];
          final out = p.join(temp!.path, '$i.jpg');
          final r = await exec.run(
            imageArgs(
              input: image.path,
              output: out,
              format: ImageFormat.jpg,
              tileGrid: image.info.tileGrid,
              hasAlpha: image.info.hasAlpha,
              displayP3: image.info.displayP3,
              maxEdge: pdfImageMaxEdge,
              quality: ImageQuality.high,
            ),
            cancel: cancel,
          );
          if (r.ok) {
            jpegs[i] = out;
          } else if (!r.cancelled) {
            errors.add((p.basename(image.path), '读不了这张图片'));
          }
          done++;
          if (!cancel.isCancelled) AppProgress.set(done * 90 ~/ images.length, '正在准备图片 $done/${images.length}');
        }
      }

      await Future.wait(List.generate(3, (_) => worker()));
      final ready = jpegs.whereType<String>().toList();
      if (!cancel.isCancelled && !_disposed && ready.isNotEmpty) {
        AppProgress.set(95, '正在合成 PDF...');
        final first = images[jpegs.indexWhere((j) => j != null)].path;
        final out = pdfOutputPath(
          first,
          base,
          suffix: ready.length > 1 ? '_等${ready.length}张' : '',
          extension: '.pdf',
          taken: _taken({}),
        );
        if (await PdfFile.fromJpegs(ready, out, cancelled: () => cancel.isCancelled) case final saved?) {
          outputs.add(saved);
          pages = ready.length;
        }
      }
    } on PdfProblem catch (e) {
      errors.add(('合成 PDF', e.message));
    } on FileSystemException catch (e) {
      errors.add(('合成 PDF', '写不了文件：${e.osError?.message ?? e.message}'));
    } catch (e) {
      errors.add(('合成 PDF', '$e'));
    } finally {
      try {
        if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件夹删不掉不影响结果。
      }
      _finish(outputs.length);
    }
    final copied = outputs.isNotEmpty && !cancel.isCancelled && await FileClipboard.copyFile(outputs.single);
    if (_disposed) return null;
    onDone(
      PdfResult(
        kind: PdfJobKind.fromImages,
        outputs: outputs,
        errors: errors,
        cancelled: cancel.isCancelled,
        pages: pages,
        copiedToClipboard: copied,
      ),
    );
    return null;
  }

  CancelToken _start(String text) {
    _busy = true;
    _busyText = text;
    _notify();
    return _cancel = CancelToken();
  }

  void _finish(int made) {
    final stopped = _cancel?.isCancelled ?? false;
    _busy = false;
    _cancel = null;
    if (!_disposed) {
      if (stopped) {
        AppProgress.stopped(made: made);
      } else if (made > 0) {
        AppProgress.set(100, '已完成');
      } else {
        AppProgress.reset();
      }
    }
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }
}

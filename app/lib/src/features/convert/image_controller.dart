import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/file_clipboard.dart';

/// 拖入的一张图片和读出来的信息。
class ImageItem {
  const ImageItem(this.path, this.info, {this.bytes = 0});
  final String path;
  final PictureInfo info;

  /// 文件大小；读不出来时为 0。
  final int bytes;
}

/// 拖入图片的检查结果：能处理的图片，和“跳过了哪些”之类的提示。
typedef ImageDrop = ({List<ImageItem> images, List<String> notes});

/// 用户在面板里点的那一项：转成什么格式 / 压小一点 / 做成图标 / 合成一个 PDF。
class ImageChoice {
  const ImageChoice.format(ImageFormat this.format) : action = ImageAction.format;
  const ImageChoice.compress() : action = ImageAction.compress, format = null;
  const ImageChoice.ico() : action = ImageAction.ico, format = null;

  /// 合成一个 PDF：不走这里的 [ImageConvertController.run]，由页面交给 PDF 那边处理。
  const ImageChoice.pdf() : action = ImageAction.pdf, format = null;

  final ImageAction action;
  final ImageFormat? format;

  @override
  bool operator ==(Object other) => other is ImageChoice && other.action == action && other.format == format;

  @override
  int get hashCode => Object.hash(action, format);
}

/// 一批图片处理完的结果。
class ImageResult {
  const ImageResult({
    required this.action,
    required this.outputs,
    required this.errors,
    this.folder,
    this.cancelled = 0,
    this.skipped = 0,
    this.notSmaller = 0,
    this.bytesBefore = 0,
    this.bytesAfter = 0,
    this.copiedToClipboard = false,
  });

  final ImageAction action;
  final List<String> outputs;

  /// 失败的文件和原因。
  final List<(String, String)> errors;

  /// 新建的输出文件夹；只有一张、直接放桌面时为 null。
  final String? folder;
  final int cancelled;

  /// 不用处理的张数：已经是这种格式。
  final int skipped;

  /// 压缩后没有变小的张数（原图已经压得很小），成品不保留。
  final int notSmaller;

  /// 压缩前后的总大小（只算留下成品的那些）。
  final int bytesBefore;
  final int bytesAfter;

  /// 只有一张时，成品已复制到剪贴板。
  final bool copiedToClipboard;
}

/// 图片转换的流程：读图片信息 → 规划输出 → 入队 → 整批结束回调。命令和文件名规则在 feijian_core 里。
class ImageConvertController extends ChangeNotifier {
  /// 本页排进队列、还没做完的任务（停止只停这些）。
  // 排进队列就刷新页面，停止按钮马上出来。
  late final _running = PageJobs(() {
    if (!_disposed) notifyListeners();
  });

  /// 有文件正在队列里出。
  bool get encoding => _running.active;

  /// 停止本页正在出的：没做完的取消，做好的留着（审查 R12）。
  void stopEncoding() => _running.stop(engine.queue);

  ImageConvertController(this.engine, {String Function()? outputBase, DateTime Function()? now})
    : _outputBase = outputBase ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now;

  final EngineService engine;
  final String Function() _outputBase;
  final DateTime Function() _now;
  final List<StreamSubscription<List<JobState>>> _subs = [];
  bool _disposed = false;

  bool _inspecting = false;

  /// 正在读取拖入的图片。
  bool get inspecting => _inspecting;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 读出每张图片的尺寸、有没有透明、是不是广色域；读不了的跳过并提示。
  Future<ImageDrop> inspect(List<String> files) async {
    _inspecting = true;
    _notify();
    try {
      final exec = engine.executor;
      if (exec == null) return (images: <ImageItem>[], notes: [engine.unavailableReason ?? 'FFmpeg 不可用']);
      final infos = List<PictureInfo?>.filled(files.length, null);
      var next = 0;
      Future<void> worker() async {
        while (next < files.length && !_disposed) {
          final i = next++;
          try {
            infos[i] = await _probe(exec, files[i]);
          } catch (_) {}
        }
      }

      await Future.wait(List.generate(4, (_) => worker()));
      final bad = [
        for (final (i, info) in infos.indexed)
          if (info == null) p.basename(files[i]),
      ];
      return (
        images: [
          for (final (i, info) in infos.indexed)
            if (info != null) ImageItem(files[i], info, bytes: _size(files[i]) ?? 0),
        ],
        notes: [if (bad.isNotEmpty) '${bad.take(3).join('、')}${bad.length > 3 ? ' 等 ${bad.length} 张' : ''}无法读取，已跳过'],
      );
    } finally {
      _inspecting = false;
      _notify();
    }
  }

  static Future<PictureInfo> _probe(MediaExecutor exec, String path) async {
    if (exec is ImageProber) return (exec as ImageProber).probeImage(path);
    // 没有专门读图片的执行层时按普通画面读（读不出切块、色域，够普通图片用）。
    final r = await exec.probe(path);
    if (!r.hasVideo || r.width == null || r.height == null) throw const FormatException('不是图片');
    return PictureInfo(width: r.width!, height: r.height!, hasAlpha: r.hasAlpha);
  }

  /// 这张图按 [choice] 该存成什么格式。“转成 JPG”时带透明背景的存 PNG。
  static ImageFormat formatFor(ImageItem image, ImageChoice choice) => switch (choice.action) {
    ImageAction.format => imageTargetFormat(choice.format!, hasAlpha: image.info.hasAlpha),
    ImageAction.compress => imageCompressFormat(image.path, hasAlpha: image.info.hasAlpha),
    ImageAction.ico => ImageFormat.ico,
    ImageAction.pdf => ImageFormat.jpg,
  };

  /// 这张图不用处理：已经是要转成的格式（透明的 PNG 点“转成 JPG”也算，它本来就该是 PNG）。
  static bool isNoOp(ImageItem image, ImageChoice choice) =>
      choice.action == ImageAction.format && formatFor(image, choice).matches(lowerExtension(image.path));

  /// “压小一点”的参数：长边超过 [imageCompressEdge] 先缩小，再按“均衡”压。
  static List<String> _compressArgs(ImageItem image, String output) => imageArgs(
    input: image.path,
    output: output,
    format: imageCompressFormat(image.path, hasAlpha: image.info.hasAlpha),
    tileGrid: image.info.tileGrid,
    hasAlpha: image.info.hasAlpha,
    displayP3: image.info.displayP3,
    maxEdge: imageCompressEdge,
    quality: ImageQuality.balanced,
  );

  /// 估一下“压小一点”后整批有多大：先真压最多 3 张（放临时文件夹，压完就删），按压缩比例推算其余的。
  /// 返回 (原来, 压完)；估不出来时为 null。压完没变小的按原大小算（这种成品不会留）。
  Future<(int, int)?> estimateCompressed(List<ImageItem> images) async {
    final exec = engine.executor;
    final total = images.fold(0, (sum, i) => sum + i.bytes);
    if (exec == null || total == 0) return null;
    final sample = images.where((i) => i.bytes > 0).take(3).toList();
    Directory? dir;
    try {
      dir = await Directory.systemTemp.createTemp('feijian_est');
      var before = 0, after = 0;
      for (final (i, image) in sample.indexed) {
        if (_disposed) return null;
        final format = imageCompressFormat(image.path, hasAlpha: image.info.hasAlpha);
        final out = p.join(dir.path, '$i${format.extension}');
        final r = await exec.run(_compressArgs(image, out));
        final size = r.ok ? _size(out) : null;
        if (size == null) continue;
        before += image.bytes;
        after += size < image.bytes ? size : image.bytes;
      }
      if (before == 0) return null;
      return (total, (total * after / before).round());
    } catch (_) {
      return null;
    } finally {
      try {
        await dir?.delete(recursive: true);
      } on FileSystemException {
        // 临时文件夹系统会清。
      }
    }
  }

  /// 开始处理。只有一张时直接放桌面，多张放进 `非丨图片_时间` 文件夹。返回错误文字，成功入队返回 null。
  Future<String?> run(List<ImageItem> images, ImageChoice choice, {required void Function(ImageResult) onDone}) async {
    final queue = engine.queue;
    if (queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (choice.action == ImageAction.pdf) return '合成 PDF 不在这里处理';
    final todo = images.where((i) => !isNoOp(i, choice)).toList();
    final skipped = images.length - todo.length;
    if (todo.isEmpty) {
      return choice.action == ImageAction.format ? '这些图片已经是 ${choice.format!.label} 格式了' : '没有可处理的图片';
    }
    final base = _outputBase();
    final String folder;
    try {
      folder = todo.length == 1 ? base : await createUniqueFolder(p.join(base, imageFolderName(_now())));
    } on FileSystemException catch (e) {
      return '无法创建输出文件夹：${e.path ?? ''}\n${e.osError?.message ?? e.message}';
    }
    if (_disposed) return null;
    final reserved = <String>{};
    final taken = outputTaken(queue);
    final jobs = <FfmpegJob>[];
    for (final image in todo) {
      final format = formatFor(image, choice);
      final out = imageOutputPath(
        image.path,
        folder,
        action: choice.action,
        format: format,
        taken: (c) => reserved.contains(p.normalize(c).toLowerCase()) || taken(c),
      );
      reserved.add(p.normalize(out).toLowerCase());
      jobs.add(
        FfmpegJob(
          title: p.basename(image.path),
          group: '转换',
          outputPath: out,
          args: choice.action == ImageAction.compress
              ? _compressArgs(image, out)
              : imageArgs(
                  input: image.path,
                  output: out,
                  format: format,
                  tileGrid: image.info.tileGrid,
                  hasAlpha: image.info.hasAlpha,
                  displayP3: image.info.displayP3,
                  iconSizes: icoSizesFor(image.info.longEdge),
                ),
        ),
      );
    }
    final onDesktop = folder == base;
    _running.add(jobs);
    _subs.add(
      watchBatch(queue, jobs, (states) async {
        _running.finish(jobs);
        if (!_disposed) notifyListeners();
        final outputs = <String>[];
        var notSmaller = 0, before = 0, after = 0;
        for (final (i, s) in states.indexed) {
          if (s.status != JobStatus.succeeded) continue;
          final out = s.outputPath;
          if (choice.action == ImageAction.compress) {
            // 原图已经压得很小时，再压反而变大：成品不留。
            final was = _size(todo[i].path), now = _size(out);
            if (was != null && now != null && now >= was) {
              notSmaller++;
              try {
                await File(out).delete();
              } on FileSystemException {
                // 删不掉就留着。
              }
              continue;
            }
            before += was ?? 0;
            after += now ?? 0;
          }
          outputs.add(out);
        }
        if (!onDesktop && outputs.isEmpty) await removeIfEmpty(folder);
        var copied = false;
        if (onDesktop && outputs.length == 1) copied = await FileClipboard.copyFile(outputs.single);
        if (_disposed) return;
        onDone(
          ImageResult(
            action: choice.action,
            outputs: outputs,
            errors: [
              for (final (i, s) in states.indexed)
                if (s.status == JobStatus.failed) (p.basename(todo[i].path), s.error ?? '处理失败'),
            ],
            cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
            folder: onDesktop ? null : folder,
            skipped: skipped,
            notSmaller: notSmaller,
            bytesBefore: before,
            bytesAfter: after,
            copiedToClipboard: copied,
          ),
        );
      }),
    );
    queue.addAll(jobs);
    return null;
  }

  static int? _size(String path) {
    try {
      return File(path).lengthSync();
    } on FileSystemException {
      return null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }
}

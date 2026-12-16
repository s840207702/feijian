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

/// 一批处理的结果。
class GaihuaResult {
  const GaihuaResult({
    required this.outputs,
    required this.errors,
    this.folder,
    this.copiedToClipboard,
    this.cancelled = 0,
    this.trimmed = const [],
  });

  final List<String> outputs;

  /// 失败的文件（显示用的名字，同名文件带上所在文件夹）及原因。
  final List<(String, String)> errors;

  /// 新建的输出目录；单个格式转换直接放桌面时为 null（4.0 不自动打开桌面）。
  final String? folder;

  /// 单个 GIF 输出到桌面后复制到剪贴板（4.0 的行为）。
  final String? copiedToClipboard;

  /// 被取消（任务列表里取消、或停止生成 GIF）的个数。
  final int cancelled;

  /// 为了压到 10MB 以下截短了的 GIF：文件名和保留的秒数。
  final List<(String, double)> trimmed;
}

/// 拖入的一个视频读出来的信息。
class GaihuaVideo {
  const GaihuaVideo({
    required this.path,
    this.width,
    this.height,
    this.duration,
    this.videoDuration,
    this.startOffset = 0,
    this.hasAlpha = false,
  });

  final String path;

  /// 实际显示的宽高（手机竖拍按竖屏，非方形像素按还原后的比例）。
  final int? width;
  final int? height;
  final double? duration;
  final double? videoDuration;
  final double startOffset;
  final bool hasAlpha;
}

/// 拖入文件的检查结果：要么有可处理的视频，要么是提示文字。
///
/// [currentSize] / [currentFormat] 是整批共同的尺寸、格式，用来在选择框里把“当前已是”的卡片禁用；
/// 一批里不止一种时为 null，全部可选。[notes] 是跳过了哪些文件之类的提示。
typedef GaihuaDrop = ({
  List<String> videos,
  String? title,
  String? message,
  (int, int)? currentSize,
  String? currentFormat,
  List<String> notes,
});

class GaihuaController extends ChangeNotifier {
  /// 本页排进队列、还没做完的任务（停止只停这些）。
  // 排进队列就刷新页面，停止按钮马上出来。
  late final _running = PageJobs(() {
    if (!_disposed) notifyListeners();
  });

  /// 有文件正在队列里出。
  bool get encoding => _running.active;

  /// 停止本页正在出的：没做完的取消，做好的留着（审查 R12）。
  void stopEncoding() => _running.stop(engine.queue);

  GaihuaController(this.engine, {String Function()? outputBase, DateTime Function()? now, this.workDir})
    : _outputBase = outputBase ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now;

  final EngineService engine;
  final String Function() _outputBase;
  final DateTime Function() _now;
  final Directory? workDir;
  final List<StreamSubscription<List<JobState>>> _subs = [];
  final Map<String, GaihuaVideo> _info = {};
  CancelToken? _gifCancel;
  bool _disposed = false;

  bool _gifBusy = false;
  bool get gifBusy => _gifBusy;

  bool _inspecting = false;

  /// 正在读取拖入的视频。
  bool get inspecting => _inspecting;

  MediaExecutor get _exec => engine.executor!;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 4.0 `dropEvent`：文件和文件夹（递归）里找支持的视频，并读出尺寸、时长。
  ///
  /// 4.0 转格式时不同格式的视频要分开拖；5.0 每个文件单独转码，不再限制（混在一起时选择框不禁用任何格式）。
  /// 读不了、没有画面的文件跳过并提示。
  Future<GaihuaDrop> inspect(List<String> paths) async {
    _inspecting = true;
    _notify();
    try {
      return await _inspect(paths);
    } finally {
      _inspecting = false;
      _notify();
    }
  }

  Future<GaihuaDrop> _inspect(List<String> paths) async {
    final skippedDirs = <String>[];
    final candidates = (await collectFiles(paths, skipped: skippedDirs)).where(isGaihuaVideo).toList();
    final notes = <String>[if (skippedDirs.isNotEmpty) '${skippedDirs.length} 个文件夹无法读取，已跳过'];
    if (candidates.isEmpty) {
      return (
        videos: <String>[],
        title: '格式不支持',
        message:
            '未找到支持的视频文件！\n\n支持的格式：MP4、MOV、AVI、MKV、WMV、FLV、WEBM、M4V、3GP、MPEG、MPG、TS'
            '${notes.isEmpty ? '' : '\n\n${notes.join('\n')}'}',
        currentSize: null,
        currentFormat: null,
        notes: notes,
      );
    }
    final infos = List<GaihuaVideo?>.filled(candidates.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < candidates.length && !_disposed) {
        final i = next++;
        try {
          final r = await _exec.probe(candidates[i]);
          if (!r.hasVideo) continue;
          infos[i] = GaihuaVideo(
            path: candidates[i],
            width: r.width == null ? null : r.displayWidth,
            height: r.height == null ? null : r.displayHeight,
            duration: r.duration == null ? null : r.duration!.inMicroseconds / 1e6,
            videoDuration: r.videoDuration,
            startOffset: r.videoStartOffset,
            hasAlpha: r.hasAlpha,
          );
        } catch (_) {}
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    final found = infos.whereType<GaihuaVideo>().toList();
    final bad = [
      for (final (i, v) in infos.indexed)
        if (v == null) p.basename(candidates[i]),
    ];
    if (bad.isNotEmpty) {
      notes.add('${bad.take(3).join('、')}${bad.length > 3 ? ' 等 ${bad.length} 个' : ''}无法读取或没有画面，已跳过');
    }
    if (found.isEmpty) {
      return (
        videos: <String>[],
        title: '无法处理',
        message: notes.join('\n'),
        currentSize: null,
        currentFormat: null,
        notes: notes,
      );
    }
    for (final v in found) {
      _info[v.path] = v;
    }
    final sizes = found.map((v) => (v.width, v.height)).toSet();
    final formats = found.map((v) => p.extension(v.path).toLowerCase()).toSet();
    final size = sizes.length == 1 ? sizes.single : null;
    return (
      videos: [for (final v in found) v.path],
      title: null,
      message: null,
      currentSize: size == null || size.$1 == null || size.$2 == null ? null : (size.$1!, size.$2!),
      currentFormat: formats.length == 1 ? formats.single : null,
      notes: notes,
    );
  }

  /// 拖入时读出来的视频信息（处理面板的文件条用）；没读过的为 null。
  GaihuaVideo? infoOf(String path) => _info[path];

  /// 视频的显示尺寸（尺寸框里把当前尺寸标成不可选）。
  Future<(int, int)?> probeSize(String video) async {
    final info = await _videoInfo(video);
    if (info?.width == null || info?.height == null) return null;
    return (info!.width!, info.height!);
  }

  Future<GaihuaVideo?> _videoInfo(String path) async {
    final cached = _info[path];
    if (cached != null) return cached;
    try {
      final r = await _exec.probe(path);
      return _info[path] = GaihuaVideo(
        path: path,
        width: r.width == null ? null : r.displayWidth,
        height: r.height == null ? null : r.displayHeight,
        duration: r.duration == null ? null : r.duration!.inMicroseconds / 1e6,
        videoDuration: r.videoDuration,
        startOffset: r.videoStartOffset,
        hasAlpha: r.hasAlpha,
      );
    } catch (_) {
      return null;
    }
  }

  /// 改尺寸：一个直接放桌面，多个放进桌面 `非丨尺寸_时间` 目录；名字带上比例。
  Future<String?> resize(List<String> videos, SizeOption size, {required void Function(GaihuaResult) onDone}) =>
      _enqueue(
        videos,
        resize: true,
        output: (v, folder, taken) => gaihuaOutputPath(v, folder, ratio: size.ratio, taken: taken),
        args: (v, out) => resizeArgs(input: v, output: out, width: size.width, height: size.height),
        // 音频编码放不进原来的容器时（少见），改成重新编码音频再试。
        fallback: (v, out) =>
            resizeArgs(input: v, output: out, width: size.width, height: size.height, copyAudio: false),
        onDone: onDone,
      );

  /// 转格式：单个直接输出到桌面，多个输出到 `非丨格式_时间`。GIF 单独处理（要反复压缩到 10MB 以下）。
  Future<String?> convert(List<String> videos, String format, {required void Function(GaihuaResult) onDone}) {
    if (format == '.gif') return _convertGifs(videos, onDone: onDone);
    return _enqueue(
      videos,
      resize: false,
      output: (v, folder, taken) => gaihuaOutputPath(v, folder, format: format, taken: taken),
      args: (v, out) => convertArgs(input: v, output: out),
      onDone: onDone,
    );
  }

  /// 本批输出路径：已存在的文件或文件夹、队列里还没写完的任务、本批已分配的都算占用（不区分大小写）。
  String Function(String input) _allocator(String folder, String Function(String, String, bool Function(String)) name) {
    final reserved = <String>{};
    final taken = outputTaken(engine.queue);
    return (input) {
      final out = name(input, folder, (c) => reserved.contains(p.normalize(c).toLowerCase()) || taken(c));
      reserved.add(p.normalize(out).toLowerCase());
      return out;
    };
  }

  /// 输出目录：同一秒内连开两批时加 _2，两批不会写进同一个文件夹。
  Future<String> _folder({required bool resize, required int count}) async {
    final base = _outputBase();
    if (!gaihuaUsesFolder(count: count)) return base;
    return createUniqueFolder(p.join(base, gaihuaFolderName(resize: resize, now: _now())));
  }

  /// 失败列表里显示的名字：同名文件带上所在文件夹，分得清是哪一个。
  static String _displayName(String path, Iterable<String> all) {
    final name = p.basename(path);
    final dup = all.where((o) => p.basename(o).toLowerCase() == name.toLowerCase()).length > 1;
    return dup ? p.join(p.basename(p.dirname(path)), name) : name;
  }

  Future<String?> _enqueue(
    List<String> videos, {
    required bool resize,
    required String Function(String, String, bool Function(String)) output,
    required List<String> Function(String input, String output) args,
    List<String> Function(String input, String output)? fallback,
    required void Function(GaihuaResult) onDone,
  }) async {
    final queue = engine.queue;
    if (queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (videos.isEmpty) return '没有可处理的视频';
    final String folder;
    try {
      folder = await _folder(resize: resize, count: videos.length);
    } on FileSystemException catch (e) {
      return '无法创建输出文件夹：${e.path ?? ''}\n${e.osError?.message ?? e.message}';
    }
    final infos = [for (final v in videos) await _videoInfo(v)];
    if (_disposed) return null;
    final next = _allocator(folder, output);
    final jobs = <FfmpegJob>[];
    for (final (i, v) in videos.indexed) {
      final out = next(v);
      final seconds = infos[i]?.duration;
      jobs.add(
        FfmpegJob(
          title: p.basename(v),
          group: '改画',
          outputPath: out,
          duration: seconds == null ? null : Duration(microseconds: (seconds * 1e6).round()),
          args: args(v, out),
          fallbackArgs: fallback?.call(v, out),
        ),
      );
    }
    final onDesktop = folder == _outputBase();
    _running.add(jobs);
    _subs.add(
      watchBatch(queue, jobs, (states) async {
        _running.finish(jobs);
        if (!_disposed) notifyListeners();
        final outputs = [
          for (final s in states)
            if (s.status == JobStatus.succeeded) s.outputPath,
        ];
        if (!onDesktop && outputs.isEmpty) await removeIfEmpty(folder);
        if (_disposed) return;
        onDone(
          GaihuaResult(
            outputs: outputs,
            errors: [
              for (final (i, s) in states.indexed)
                if (s.status == JobStatus.failed) (_displayName(videos[i], videos), s.error ?? '处理失败'),
            ],
            cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
            folder: onDesktop ? null : folder,
          ),
        );
      }),
    );
    queue.addAll(jobs);
    return null;
  }

  // ---------------------------------------------------------------------------
  // GIF
  // ---------------------------------------------------------------------------

  /// 停止生成 GIF（正在生成的那个和后面排着的都不再继续）。
  void cancelGif() => _gifCancel?.cancel();

  Future<String?> _convertGifs(List<String> videos, {required void Function(GaihuaResult) onDone}) async {
    if (engine.executor == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (_gifBusy) return '上一批 GIF 还在转换，请稍等';
    if (videos.isEmpty) return '没有可处理的视频';
    _gifBusy = true;
    final cancel = _gifCancel = CancelToken();
    _notify();
    final outputs = <String>[];
    final errors = <(String, String)>[];
    final trimmed = <(String, double)>[];
    var cancelled = 0;
    String? folder;
    try {
      folder = await _folder(resize: false, count: videos.length);
      final next = _allocator(folder, (v, f, taken) => gaihuaOutputPath(v, f, format: '.gif', taken: taken));
      final work = workDir ?? Directory.systemTemp;
      await work.create(recursive: true);
      for (final (i, v) in videos.indexed) {
        if (cancel.isCancelled || _disposed) {
          cancelled = videos.length - i;
          break;
        }
        final out = next(v);
        final prefix = videos.length > 1 ? '(${i + 1}/${videos.length}) ' : '';
        Directory? temp;
        try {
          temp = await work.createTemp('gif_convert_');
          final r = await convertVideoToGif(
            _exec,
            v,
            out,
            tempDir: temp.path,
            cancel: cancel,
            info: await _videoInfo(v),
            onProgress: (pct) => AppProgress.set(pct, '$prefix正在生成 GIF...'),
          );
          outputs.add(r.output);
          if (r.trimmedTo != null) trimmed.add((p.basename(r.output), r.trimmedTo!));
        } catch (e) {
          if (cancel.isCancelled) {
            cancelled = videos.length - i;
            break;
          }
          errors.add((_displayName(v, videos), e is GifConversionException ? e.message : '$e'));
        } finally {
          try {
            if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
          } on FileSystemException {
            // 临时文件夹删不掉不影响结果。
          }
        }
      }
    } on FileSystemException catch (e) {
      errors.add(('输出文件夹', '无法创建：${e.path ?? ''} ${e.osError?.message ?? e.message}'));
    } finally {
      _gifBusy = false;
      _gifCancel = null;
      _notify();
    }
    if (_disposed) return null;
    if (cancelled > 0) {
      AppProgress.stopped(made: outputs.length);
    } else if (outputs.isEmpty) {
      AppProgress.reset();
    } else {
      AppProgress.set(100, 'GIF 已生成');
    }
    final onDesktop = folder == null || folder == _outputBase();
    if (!onDesktop && outputs.isEmpty) await removeIfEmpty(folder);
    String? copied;
    if (onDesktop && outputs.length == 1 && await FileClipboard.copyFile(outputs.single)) copied = outputs.single;
    if (_disposed) return null;
    onDone(
      GaihuaResult(
        outputs: outputs,
        errors: errors,
        folder: onDesktop ? null : folder,
        copiedToClipboard: copied,
        cancelled: cancelled,
        trimmed: trimmed,
      ),
    );
    return null;
  }

  @override
  void dispose() {
    _disposed = true;
    _gifCancel?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }
}

class GifConversionException implements Exception {
  GifConversionException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// GIF 转换的结果：用了哪一档，截短时保留了多少秒。
typedef GifOutcome = ({GifProfile profile, double? trimmedTo, String output});

/// 4.0 `convert_video_to_gif`：按档位依次尝试，第一个严格小于 10MB 的结果作为成品；
/// 全部超过时按体积估算截短时长，最小档也不行就报错。[onProgress] 为 0~100。
/// [info] 是拖入时读到的视频信息，没有时现读。
Future<GifOutcome> convertVideoToGif(
  MediaExecutor exec,
  String input,
  String output, {
  required String tempDir,
  CancelToken? cancel,
  GaihuaVideo? info,
  void Function(int percent)? onProgress,
  int maxBytes = gifSizeLimitBytes,
}) async {
  final GaihuaVideo v;
  if (info != null) {
    v = info;
  } else {
    final ProbeResult probe;
    try {
      probe = await exec.probe(input);
    } catch (e) {
      throw GifConversionException('无法读取视频：$e');
    }
    v = GaihuaVideo(
      path: input,
      width: probe.width == null ? null : probe.displayWidth,
      height: probe.height == null ? null : probe.displayHeight,
      duration: probe.duration == null ? null : probe.duration!.inMicroseconds / 1e6,
      videoDuration: probe.videoDuration,
      startOffset: probe.videoStartOffset,
      hasAlpha: probe.hasAlpha,
    );
  }
  final width = v.width ?? 0, height = v.height ?? 0;
  if (width <= 0 || height <= 0) throw GifConversionException('未读取到有效的视频尺寸');
  // 截短按画面本身的时长估算（音轨比画面长时，容器时长更长）。
  final duration = v.videoDuration ?? v.duration ?? 0;

  var last = -1;
  void emit(int value) {
    final clamped = value.clamp(0, 100);
    if (clamped <= last) return;
    last = clamped;
    onProgress?.call(clamped);
  }

  final sizes = <int>[];
  var saved = output;
  Future<int> attempt(GifProfile profile, double? limit, int index, (int, int) bounds) async {
    final temp = p.join(tempDir, 'attempt_${index}_${profile.label}.gif');
    final palette = p.join(tempDir, 'palette_$index.png');
    final effective = limit ?? duration;
    final total = effective > 0 ? Duration(microseconds: (effective * 1e6).round()) : null;
    final span = bounds.$2 - bounds.$1;
    void report(double f, double from, double to) =>
        emit((bounds.$1 + (from + f.clamp(0.0, 1.0) * (to - from)) * span).round());

    String fail(RunResult r) {
      final log = r.log.trim();
      return 'FFmpeg 转 GIF 失败：${log.length > 600 ? log.substring(log.length - 600) : log}';
    }

    final common = (alpha: v.hasAlpha, limit: limit, offset: v.startOffset);
    final r1 = await exec.run(
      gifPaletteArgs(
        input: input,
        palette: palette,
        width: width,
        height: height,
        profile: profile,
        alpha: common.alpha,
        durationLimit: common.limit,
        startOffset: common.offset,
      ),
      totalDuration: total,
      cancel: cancel,
      onProgress: (f) => report(f, 0, 0.3),
    );
    if (cancel?.isCancelled ?? false) throw GifConversionException('已取消');
    if (!r1.ok || !File(palette).existsSync()) throw GifConversionException(fail(r1));
    final r = await exec.run(
      gifArgs(
        input: input,
        palette: palette,
        output: temp,
        width: width,
        height: height,
        profile: profile,
        alpha: common.alpha,
        durationLimit: common.limit,
        startOffset: common.offset,
      ),
      totalDuration: total,
      cancel: cancel,
      onProgress: (f) => report(f, 0.3, 1),
    );
    if (cancel?.isCancelled ?? false) throw GifConversionException('已取消');
    final file = File(temp);
    if (!r.ok || !file.existsSync()) throw GifConversionException(fail(r));
    final size = file.lengthSync();
    sizes.add(size);
    if (isWithinGifSizeLimit(size, maxBytes)) {
      await Directory(p.dirname(output)).create(recursive: true);
      saved = await writeOutput(output, (temp) => file.copy(temp));
    }
    // 超限的试产物马上删掉，长视频多试几档不会堆满临时盘。
    await file.delete();
    await File(palette).delete();
    return size;
  }

  emit(5);
  var lastSize = 0;
  for (final (i, profile) in defaultGifProfiles.indexed) {
    final bounds = gifProfileProgressBounds(i + 1);
    lastSize = await attempt(profile, null, i + 1, bounds);
    emit(bounds.$2);
    if (isWithinGifSizeLimit(lastSize, maxBytes)) {
      emit(100);
      return (profile: profile, trimmedTo: null, output: saved);
    }
  }
  var limit = gifDurationCap(duration, lastSize, maxBytes);
  var index = defaultGifProfiles.length + 1;
  final totalFallback = fallbackDurationProfiles.length * 3;
  var n = 0;
  for (final profile in fallbackDurationProfiles) {
    for (var k = 0; k < 3; k++) {
      final bounds = gifFallbackProgressBounds(n++, totalFallback);
      final size = await attempt(profile, limit, index, bounds);
      index++;
      emit(bounds.$2);
      if (isWithinGifSizeLimit(size, maxBytes)) {
        emit(100);
        return (profile: profile, trimmedTo: limit, output: saved);
      }
      // 已经截到最短 1 秒还不行，同一档再试也一样，换下一档。
      if (limit <= 1.0) break;
      limit = limit * 0.82 < 1.0 ? 1.0 : limit * 0.82;
    }
  }
  final smallest = sizes.isEmpty ? 0 : sizes.reduce((a, b) => a < b ? a : b);
  throw GifConversionException('无法将 GIF 压缩到小于 ${formatMegabytes(maxBytes)}；最小尝试结果为 ${formatMegabytes(smallest)}');
}

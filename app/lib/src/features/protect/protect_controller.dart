import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/app_settings.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 取手机壳图片的本地路径（应用里从资源包导出到临时目录，测试里直接给仓库里的文件）。
typedef FrameProvider = Future<String> Function(PhoneModel model);

/// 拼贴图片是否压缩到 2MB 以下：true 压缩、false 不压缩、null 取消（4.0 的“压缩选项”）。
typedef CompressChooser = Future<bool?> Function();

/// 一次加壳的结果。
class ProtectResult {
  const ProtectResult({
    required this.outputs,
    required this.failed,
    this.folder,
    this.copiedToClipboard,
    this.cancelled = 0,
    this.notes = const [],
    this.errors = const [],
  });

  /// 失败的文件和原因（完成提示里直接写出来）。
  final List<BatchError> errors;

  final List<String> outputs;
  final int failed;
  final int cancelled;

  /// 批量时的输出目录（4.0 处理完会自动打开）。
  final String? folder;

  /// 单张图片 / 拼贴图片：要复制到剪贴板的文件。
  final String? copiedToClipboard;

  /// 跳过了哪些文件、文件夹之类的提示。
  final List<String> notes;
}

/// 加壳页的状态和流程，路由规则与 4.0 `handle_files_dropped` 相同：
///
/// * 图片区：单张 → 桌面 + 复制到剪贴板；多张 → `非丨已处理完毕_时间`；拼贴模式 ≥2 张 → `已加壳_组合_时间.png`；
/// * 视频区：单个 → 桌面 `.mov`；多个 → `视频丨已处理完毕_时间`；拼贴模式 2~4 个 → `视频拼贴_时间.mov`。
///
/// 图片在这里直接调 FFmpeg（单帧很快），视频交给任务队列（显示每个文件的进度）。
/// 每次拖入按拖入那一刻的机型和模式处理，处理中切换只影响下一批。
class ProtectController extends ChangeNotifier {
  /// 本页排进队列、还没做完的任务（停止只停这些）。
  // 排进队列就刷新页面，停止按钮马上出来。
  late final _running = PageJobs(() {
    if (!_disposed) notifyListeners();
  });

  /// 有文件正在队列里出。
  bool get encoding => _running.active;

  /// 停止本页正在出的：没做完的取消，做好的留着（审查 R12）。
  void stopEncoding() => _running.stop(engine.queue);

  ProtectController(
    this.engine, {
    required this.frameFor,
    String Function()? outputBase,
    DateTime Function()? now,
    Directory? workDir,
    this.settings,
  }) : _outputBase = outputBase ?? DesktopPaths.desktop,
       _now = now ?? DateTime.now,
       _work = workDir ?? Directory(p.join(Directory.systemTemp.path, 'feijian_protect'));

  final EngineService engine;
  final FrameProvider frameFor;
  final String Function() _outputBase;
  final DateTime Function() _now;
  final Directory _work;

  /// 记住选的机型和配色；读不到或那个机型已经没有了，用默认的。
  final AppSettings? settings;
  static const _phoneKey = 'protect.phone';

  late PhoneModel model = PhoneModel.parse(settings?.getString(_phoneKey));
  bool imageCollage = false;
  bool videoCollage = false;
  bool _imagesBusy = false;
  bool _disposed = false;
  final List<StreamSubscription<List<JobState>>> _subs = [];
  final Map<String, Future<String>> _maskJobs = {};

  bool get imagesBusy => _imagesBusy;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 换机型或配色。处理中的这一批不受影响（按拖入那一刻的机型处理）。
  void setModel(PhoneModel m) {
    if (m == model) return;
    model = m;
    _notify();
    unawaited(settings?.setString(_phoneKey, m.key).catchError((_) {}));
  }

  /// 4.0：双击海报在“单个/批量”和“拼贴”之间切换。
  void toggleImageCollage() {
    imageCollage = !imageCollage;
    _notify();
  }

  void toggleVideoCollage() {
    videoCollage = !videoCollage;
    _notify();
  }

  /// 展台上的“单个 / 拼贴”开关：图片和视频一起切（2026-12-14 起只有一个展台）。
  bool get collage => imageCollage;

  void setCollage(bool v) {
    if (imageCollage == v && videoCollage == v) return;
    imageCollage = videoCollage = v;
    _notify();
  }

  // ---------------------------------------------------------------------------
  // 展台
  // ---------------------------------------------------------------------------

  /// 上一次拖进来的东西和当时的机型、模式：之后换了机型、颜色或模式，展台上出现“按这个再出一张”。
  List<String>? lastDrop;
  String? _dropKey;

  String get _settingsKey => '${model.key}|$collage';

  /// 换过机型、颜色或模式，可以按现在的样子把上一次的东西再出一遍。
  bool get canRedo => lastDrop != null && _dropKey != _settingsKey && !_imagesBusy;

  /// 记下这一次拖进来的东西和当时的机型、模式（出完之后“再出一张”用）。
  void remember(List<String> paths) {
    lastDrop = paths;
    _dropKey = _settingsKey;
    _notify();
  }

  MediaExecutor get _exec => engine.executor ?? (throw StateError(engine.unavailableReason ?? 'FFmpeg 不可用'));

  Future<void> _run(List<String> args) async {
    final r = await _exec.run(args);
    if (!r.ok) throw Exception(r.log.split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? 'ffmpeg 出错');
  }

  /// 屏幕或拼贴格子的圆角蒙版，按尺寸缓存。同时要同一个蒙版时只生成一次；先写临时文件再改名，
  /// 写到一半退出不会留下一个以后一直被复用的坏文件。
  Future<String> _mask(int w, int h, PhoneModel m) {
    final path = p.join(_work.path, 'mask_${w}x${h}_${m.cornerRadius}.png');
    return _maskJobs[path] ??=
        () async {
          final f = File(path);
          if (f.existsSync() && f.lengthSync() > 0) return path;
          await _work.create(recursive: true);
          final tmp = '$path.${DateTime.now().microsecondsSinceEpoch}.tmp.png';
          await _run(roundedMaskArgs(width: w, height: h, radius: m.cornerRadius, output: tmp));
          await File(tmp).rename(path);
          return path;
        }().whenComplete(() {
          // 不能写成 `=> remove(...)`：remove 返回的就是这个 Future 本身，whenComplete 会一直等它自己。
          _maskJobs.remove(path);
        });
  }

  // ---------------------------------------------------------------------------
  // 图片
  // ---------------------------------------------------------------------------

  /// 图片区拖入。返回结果；没有可处理的图片、或用户取消时返回 null。正在处理上一批时直接返回 null。
  Future<ProtectResult?> handleImages(List<String> paths, {required CompressChooser chooseCompress}) async {
    if (_imagesBusy) return null;
    // 一进来就占住（以前要等文件夹列完才置忙，这期间再拖一次会同时跑两批）。
    final m = model, collage = imageCollage;
    _setImagesBusy(true);
    try {
      final skipped = <String>[];
      final files = await _collect(paths, isProtectImage, skipped);
      final notes = [if (skipped.isNotEmpty) '${skipped.length} 个文件夹无法读取，已跳过'];
      if (files.isEmpty) return notes.isEmpty ? null : ProtectResult(outputs: const [], failed: 0, notes: notes);
      if (collage && files.length >= 2) {
        final compress = await chooseCompress();
        if (compress == null || _disposed) return null;
        return await _imageCollage(files, compress, m, notes);
      }
      if (files.length == 1) return await _singleImage(files.single, m, notes);
      return await _batchImages(files, m, notes);
    } finally {
      _setImagesBusy(false);
      AppProgress.set(100, '');
    }
  }

  /// 按素材的显示方向选壳：横图用横放的手机。读不出尺寸时用竖的。
  Future<PhoneModel> _orient(String input, PhoneModel m) async {
    try {
      final pr = await _exec.probe(input);
      return m.orientedFor(pr.displayWidth, pr.displayHeight);
    } catch (_) {
      return m;
    }
  }

  Future<String> _framedPng(String input, String output, PhoneModel m) async {
    await _run(
      framedImageArgs(
        input: input,
        mask: await _mask(m.screenWidth, m.screenHeight, m),
        frame: await frameFor(m),
        output: output,
        model: m,
      ),
    );
    return output;
  }

  /// 4.0 `optimize_image_size`：大于 1.95MB 时按 √(目标/当前)×0.9 缩小，还大再缩到 0.8，直到达标。
  Future<void> _shrinkFramed(String path) async {
    var first = true;
    for (var i = 0; i < 8 && File(path).lengthSync() >= kFramedImageTargetBytes; i++) {
      final tmp = '$path.tmp.png';
      await _run(
        scalePngArgs(
          input: path,
          output: tmp,
          scale: framedImageShrink(File(path).lengthSync(), firstPass: first),
        ),
      );
      File(tmp).renameSync(path);
      first = false;
    }
  }

  /// 在临时文件上做完（加壳、压缩），成功后才改名成正式文件；失败时不留半成品。
  Future<String> _publishPng(String input, String out, PhoneModel m) => writeOutput(out, (temp) async {
    await _framedPng(input, temp, m);
    await _shrinkFramed(temp);
  });

  Future<ProtectResult> _singleImage(String input, PhoneModel m, List<String> notes) async {
    AppProgress.set(10, '');
    final plan = _planner().plan(p.join(_outputBase(), framedOutputName(input, _now(), video: false)));
    final out = await _publishPng(input, plan, await _orient(input, m));
    AppProgress.set(80, '');
    return ProtectResult(outputs: [out], failed: 0, copiedToClipboard: out, notes: notes);
  }

  Future<ProtectResult> _batchImages(List<String> inputs, PhoneModel m, List<String> notes) async {
    final now = _now();
    // 同一秒内连开两批时文件夹加 _2，两批不会写进同一个文件夹。
    final folder = await createUniqueFolder(p.join(_outputBase(), framedBatchFolder(now, video: false)));
    final planner = _planner();
    final outputs = <String>[];
    var failed = 0;
    final errors = <BatchError>[];
    for (final (i, input) in inputs.indexed) {
      if (_disposed) break;
      AppProgress.set((i * 100 / inputs.length).round(), '');
      try {
        final out = planner.plan(p.join(folder, framedOutputName(input, now, video: false)));
        outputs.add(await _publishPng(input, out, await _orient(input, m)));
      } catch (e) {
        failed++;
        errors.add((name: p.basename(input), reason: e is FileSystemException ? e.message : '$e'));
      }
    }
    if (outputs.isEmpty) await removeIfEmpty(folder);
    return ProtectResult(
      outputs: outputs,
      failed: failed,
      folder: outputs.isEmpty ? null : folder,
      notes: notes,
      errors: errors,
    );
  }

  Future<ProtectResult> _imageCollage(
    List<String> inputs,
    bool compress,
    PhoneModel portrait,
    List<String> notes,
  ) async {
    // 全是横图时用横放的手机（上下排）；有一张竖的就都用竖的，拼出来大小一致。
    final oriented = [for (final i in inputs) await _orient(i, portrait)];
    final m = oriented.every((o) => o.landscape) ? oriented.first : portrait;
    // 原尺寸拼出来太大时提前说明（100 张 iOS 截图约 4 亿像素，普通电脑会卡死或内存不足）。
    final full = imageCollageLayout(inputs.length, m.frameWidth, m.frameHeight);
    if (!compress && full.width * full.height > kCollageMaxPixels) {
      throw Exception('图片太多（${inputs.length} 张），原尺寸拼出来太大\n请选择“压缩”，或分成几批拼');
    }
    await _work.create(recursive: true);
    final temp = await _work.createTemp('collage_');
    try {
      final framed = <String>[];
      for (final (i, input) in inputs.indexed) {
        AppProgress.set((i * 50 / inputs.length).round(), '');
        framed.add(await _framedPng(input, p.join(temp.path, 'f$i.png'), m));
      }
      // 压缩时先把每张缩小再拼：反正最后要压到 2MB，不必先拼出原尺寸的大图。
      var scale = 1.0;
      if (compress && full.width * full.height > kCollageCompressPixels) {
        scale = math.sqrt(kCollageCompressPixels / (full.width * full.height));
      }
      final itemW = math.max(2, (m.frameWidth * scale).floor());
      final itemH = (m.frameHeight * itemW / m.frameWidth).ceil();
      final layout = scale < 1 ? imageCollageLayout(framed.length, itemW, itemH) : full;
      final plan = _planner().plan(p.join(_outputBase(), imageCollageName(_now())));
      final raw = p.join(temp.path, 'collage.png');
      await _run(
        imageCollageArgs(
          inputs: framed,
          width: layout.width,
          height: layout.height,
          positions: layout.positions,
          output: raw,
          scale: scale,
          itemWidth: itemW,
        ),
      );
      AppProgress.set(80, '');
      var current = raw;
      if (compress && File(raw).lengthSync() > kCollageTargetBytes) {
        // 4.0 `optimize_collage_image`：第一次 √(目标/当前)×0.9（不小于 0.5），之后 √(目标/当前)×0.9。
        // 4.0 最多缩两次、不再检查；对话框承诺“压缩到2M以下”，这里继续按同一规则缩到达标为止（最多 6 次）。
        for (var i = 0; i < 6 && File(current).lengthSync() > kCollageTargetBytes; i++) {
          final next = p.join(temp.path, 'shrink_$i.png');
          await _run(
            scalePngArgs(
              input: current,
              output: next,
              scale: collageShrink(File(current).lengthSync(), firstPass: i == 0),
            ),
          );
          current = next;
        }
        if (File(current).lengthSync() > kCollageTargetBytes) {
          notes.add('压缩后仍有 ${(File(current).lengthSync() / 1024 / 1024).toStringAsFixed(1)}MB，超过 2MB');
        }
      }
      final out = await writeOutput(plan, (temp) => File(current).copy(temp));
      return ProtectResult(outputs: [out], failed: 0, copiedToClipboard: out, notes: notes);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  // ---------------------------------------------------------------------------
  // 视频
  // ---------------------------------------------------------------------------

  /// 视频区拖入。返回提示消息；正常开始时返回 null，完成时调用 [onDone]。
  ///
  /// 读不了或没有画面的文件：批量时跳过、其余照常处理；拼贴需要每一个都能用，直接说明是哪个。
  Future<String?> handleVideos(List<String> paths, {required void Function(ProtectResult result) onDone}) async {
    final queue = engine.queue;
    if (queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    final m = model, collage = videoCollage;
    final skipped = <String>[];
    final files = await _collect(paths, isProtectVideo, skipped);
    if (files.isEmpty) return skipped.isEmpty ? '📝 未找到支持的视频文件' : '${skipped.length} 个文件夹无法读取，里面的视频没有处理';
    final notes = [if (skipped.isNotEmpty) '${skipped.length} 个文件夹无法读取，已跳过'];
    final now = _now();

    final probes = <String, ProbeResult?>{};
    for (final f in files) {
      try {
        final pr = await _exec.probe(f);
        probes[f] = pr.hasVideo ? pr : null;
      } catch (_) {
        probes[f] = null;
      }
    }
    if (_disposed) return null;
    final bad = [
      for (final f in files)
        if (probes[f] == null) p.basename(f),
    ];
    // 整批用同一种编法；HDR 原片先转成普通画面（壳是普通画面，混在一起会发灰）。
    final encoding = await engine.transparentEncoding();
    final toSdrOk = await engine.toSdrUsable();
    HdrTransfer? sdr(String f) => toSdrOk ? HdrTransfer.of(probes[f]?.colorTransfer) : null;
    if (_disposed) return null;
    final jobs = <FfmpegJob>[];
    String? folder;

    if (collage) {
      if (files.length < 2 || files.length > 4) {
        return '📝 视频拼贴功能支持2-4个视频\n\n当前选择了 ${files.length} 个视频';
      }
      if (bad.isNotEmpty) return '❌ 这些视频读不了或没有画面：\n${bad.join('\n')}';
      // 拼贴总是竖着的手机：几段视频在屏幕里上下或田字排开。
      final frame = await frameFor(m);
      final ps = [for (final f in files) probes[f]!];
      // 按实际显示方向排格子（手机竖拍以横屏编码 + 旋转保存，以前会被塞进横格）。
      final aspects = [for (final pr in ps) (pr.displayWidth ?? 16) / (pr.displayHeight ?? 9)];
      final tiles = videoCollageLayout(aspects, m);
      // 时长取画面本身最长的（音轨比画面长时，容器时长会拖出一段只有壳的尾巴）。
      final duration = ps
          .map((pr) => pr.videoDuration ?? (pr.duration?.inMicroseconds ?? 0) / 1e6)
          .reduce((a, b) => a > b ? a : b);
      if (duration <= 0) return '❌ 读不出视频时长，无法拼贴';
      final fps = ps.map((pr) => parseFrameRate(pr.frameRate)).where((f) => f <= 120).fold(0.0, math.max);
      final out = _planner().plan(p.join(_outputBase(), videoCollageName(now)));
      jobs.add(
        FfmpegJob(
          title: p.basename(out),
          group: '加壳',
          outputPath: out,
          duration: Duration(microseconds: (duration * 1e6).round()),
          args: videoCollageArgs(
            videos: files,
            masks: [for (final t in tiles) await _mask(t.width, t.height, m)],
            tiles: tiles,
            frame: frame,
            model: m,
            durationSeconds: duration,
            fps: fps > 0 ? fps : 30,
            output: out,
            encoding: encoding,
            toSdr: [for (final f in files) sdr(f)],
          ),
        ),
      );
    } else {
      final usable = [
        for (final f in files)
          if (probes[f] != null) f,
      ];
      if (bad.isNotEmpty) {
        notes.add('${bad.take(3).join('、')}${bad.length > 3 ? ' 等 ${bad.length} 个' : ''}读不了或没有画面，已跳过');
      }
      if (usable.isEmpty) return '❌ 视频都读不了或没有画面：\n${bad.take(5).join('\n')}';
      final single = files.length == 1;
      final dir = single
          ? _outputBase()
          : await createUniqueFolder(p.join(_outputBase(), framedBatchFolder(now, video: true)));
      if (single) await Directory(dir).create(recursive: true);
      if (!single) folder = dir;
      final planner = _planner();
      for (final f in usable) {
        final out = planner.plan(p.join(dir, framedOutputName(f, now, video: true)));
        final probe = probes[f]!;
        // 横屏视频（按旋转后的显示方向）用横放的手机。
        final fm = m.orientedFor(probe.displayWidth, probe.displayHeight);
        final phoneFrame = await frameFor(fm);
        final mask = await _mask(fm.screenWidth, fm.screenHeight, fm);
        final end = probe.videoDuration == null ? null : probe.videoStartOffset + probe.videoDuration!;
        List<String> args(bool copy) => framedVideoArgs(
          input: f,
          mask: mask,
          frame: phoneFrame,
          output: out,
          model: fm,
          copyAudio: copy,
          videoEnd: end,
          encoding: encoding,
          toSdr: sdr(f),
        );
        jobs.add(
          FfmpegJob(
            title: p.basename(f),
            group: '加壳',
            outputPath: out,
            duration: probe.duration,
            args: args(true),
            // 4.0 `extract_audio`：音频直接拷贝失败时改为 AAC 128k。
            fallbackArgs: args(false),
          ),
        );
      }
    }
    if (_disposed) return null;
    final batchFolder = folder;
    _running.add(jobs);
    _subs.add(
      watchBatch(queue, jobs, (states) async {
        _running.finish(jobs);
        if (!_disposed) notifyListeners();
        final outputs = [
          for (final s in states)
            if (s.status == JobStatus.succeeded) s.outputPath,
        ];
        if (batchFolder != null && outputs.isEmpty) await removeIfEmpty(batchFolder);
        if (_disposed) return;
        onDone(
          ProtectResult(
            outputs: outputs,
            failed: states.where((s) => s.status == JobStatus.failed).length,
            cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
            folder: batchFolder,
            notes: notes,
            errors: batchErrors(states),
          ),
        );
      }),
    );
    queue.addAll(jobs);
    return null;
  }

  // ---------------------------------------------------------------------------

  /// 拖入的文件 + 文件夹（递归）里符合条件的文件，按文件名自然排序（与 4.0 相同）。
  static Future<List<String>> _collect(List<String> paths, bool Function(String) accept, List<String> skipped) async {
    final files = (await collectFiles(paths, skipped: skipped)).where(accept).toList()
      ..sort((a, b) => naturalCompare(p.basename(a), p.basename(b)));
    return files;
  }

  /// 输出路径规划：磁盘上已有的、队列里还没写完的、本批已分配的（不区分大小写）都避开，重名加 `_1`、`_2`。
  /// 以前同一批里的 `片头.mp4` 和 `片头.mov` 会分到同一个 `.mov`，互相覆盖。
  _Planner _planner() => _Planner(outputTaken(engine.queue));

  void _setImagesBusy(bool v) {
    _imagesBusy = v;
    _notify();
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

class _Planner {
  _Planner(this._taken);

  final bool Function(String) _taken;
  final Set<String> _reserved = {};

  String plan(String path) {
    var candidate = path;
    final dir = p.dirname(path), stem = p.basenameWithoutExtension(path), ext = p.extension(path);
    for (var i = 1; _reserved.contains(candidate.toLowerCase()) || _taken(candidate); i++) {
      candidate = p.join(dir, '${stem}_$i$ext');
    }
    _reserved.add(candidate.toLowerCase());
    return candidate;
  }
}

/// 拖入的文件类型，用于 4.0 的“放错区域”提示。
({int images, int videos}) classifyProtectFiles(List<String> paths) {
  var images = 0, videos = 0;
  for (final path in paths) {
    if (!File(path).existsSync()) continue;
    if (isProtectImage(path)) images++;
    if (isProtectVideo(path)) videos++;
  }
  return (images: images, videos: videos);
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_settings.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 生成水印图：给定文字、画面尺寸和样式，返回透明 PNG 路径。给了 [image]（一张图片的路径）就用图片当水印，不用文字。应用里用 WatermarkRenderer，测试里可以替换。
///
/// 预览图是缩小过的：[sourceWidth]、[sourceHeight] 是成片的尺寸，水印按同样的比例缩小。
typedef OverlayProvider = Future<String> Function(
  String text,
  int width,
  int height,
  WatermarkStyle style, {
  int? sourceWidth,
  int? sourceHeight,
  String? image,
});

/// 预览取的是哪一帧、“随机”位置落在哪：调样式时这两样不变，只有水印跟着变。
class WatermarkPreviewSpot {
  WatermarkPreviewSpot({required this.index, required this.seconds, required this.x, required this.y});

  final int index;
  final double seconds;
  final double x;
  final double y;

  /// 截那一帧的任务，整个 spot 只截一次；调样式不会打断它，换一帧 / 换视频 / 关对话框（[WatermarkController.releaseSpot]）才取消。
  final CancelToken cancel = CancelToken();
  Future<void>? grabbing;

  /// 截好的那一帧和它实际的尺寸。
  String? frame;
  int width = 0;
  int height = 0;

  /// “看原大小”用的整幅画面（不缩小），第一次点的时候才截。
  Future<void>? grabbingFull;
  String? fullFrame;
  int fullWidth = 0;
  int fullHeight = 0;
}

/// 列表里的一个视频。
class WatermarkFile {
  const WatermarkFile({
    required this.path,
    required this.size,
    this.duration,
    this.width,
    this.height,
    this.videoDuration,
    this.audioCodec,
    this.fps,
    this.bitRate,
    this.videoCodec,
    this.colorTransfer,
  });

  /// 画面的传输特性：HDR 的原片要单独处理（保留 HDR 或转成普通画面）。
  final String? colorTransfer;

  /// 帧率、画面的码率和编码名：定成片码率用（不比原片大出一截）。
  final double? fps;
  final int? bitRate;
  final String? videoCodec;

  final String path;
  final int size;
  final double? duration;

  /// 实际显示的宽高（手机竖拍按竖屏、非方形像素按还原后的比例），水印图按它画。
  final int? width;
  final int? height;

  /// 画面本身的时长：预览截帧不能超过它（音轨比画面长时容器时长更长）。
  final double? videoDuration;
  final String? audioCodec;

  String get name => p.basename(path);
}

/// 一批水印结束后的结果。
class WatermarkBatchResult {
  const WatermarkBatchResult({
    required this.outputs,
    required this.failed,
    required this.cancelled,
    required this.outputFolder,
    required this.single,
    this.cpuFallback = 0,
    this.errors = const [],
  });

  /// 失败的文件和原因（完成提示里直接写出来）。
  final List<BatchError> errors;

  final List<String> outputs;
  final int failed;
  final int cancelled;

  /// 硬件编码失败、改用 CPU 重新生成的个数。
  final int cpuFallback;

  /// 输出所在目录：单个视频是桌面，多个是“水印视频_时间”。
  final String outputFolder;
  final bool single;
}

/// 水印页的状态和流程：拖入视频 → 填水印文字 → 预览 / 开始执行 → 停止 → 整批结束。
class WatermarkController extends ChangeNotifier {
  WatermarkController(
    this.engine, {
    required this.overlay,
    String Function()? outputBase,
    DateTime Function()? now,
    Random? random,
    Directory? previewDir,
    this.settings,
    this.checkImage,
  }) : _outputBase = outputBase ?? DesktopPaths.desktop,
       _now = now ?? DateTime.now,
       _random = random ?? Random(),
       _previewDir = previewDir ?? Directory(p.join(Directory.systemTemp.path, 'feijian_watermark', 'preview'));

  final EngineService engine;
  final OverlayProvider overlay;

  /// 样式存在哪；为空（测试）时不读不存。
  final AppSettings? settings;

  /// 选图时先验一下这张图能不能用（打不开、太大），返回要告诉用户的话。应用里是 WatermarkRenderer.checkImage。
  final Future<String?> Function(String path)? checkImage;
  static const _styleKey = 'watermark.style';
  static const _imageKey = 'watermark.image';
  static const _presetsKey = 'watermark.presets';
  final String Function() _outputBase;
  final DateTime Function() _now;
  final Random _random;
  final Directory _previewDir;

  List<WatermarkFile> _files = const [];
  bool _loading = false;
  bool _starting = false;
  bool _disposed = false;

  /// 每次拖入加 1：前一次还没读完又拖入时，旧结果作废。
  int _scanId = 0;

  /// 准备阶段（生成水印图、规划输出）点了“停止处理”。
  bool _stopRequested = false;
  final Set<String> _jobIds = {};
  final List<StreamSubscription<List<JobState>>> _batchSubs = [];

  String text = '';

  /// 用图片当水印（logo）时是图片的路径；为空就用 [text]。记在设置里，下次打开还在。
  late String? _image = _loadImage();
  String? get image => _image;

  /// 每换一次水印图片加 1。
  int imageVersion = 0;

  /// 有没有东西可打：选了图片，或者填了文字。
  bool get hasWatermark => _image != null || text.trim().isNotEmpty;

  String? _loadImage() {
    try {
      final path = settings?.getString(_imageKey);
      // 上次的图片已经不在了（删了、移走了）就当没选。
      return path != null && isWatermarkImage(path) && File(path).existsSync() ? path : null;
    } catch (_) {
      return null;
    }
  }

  /// 选一张图片当水印；传 null 改回文字。返回要提示用户的话，没问题时返回 null。
  /// 同一个路径再选一次也算换图（图片可能在外面改过了）：[imageVersion] 加 1，缩略图和预览跟着重出。
  Future<String?> setImage(String? path) async {
    if (processing) return '正在处理，等这一批结束再换水印';
    if (path != null) {
      if (!isWatermarkImage(path)) return '这个文件不能当水印，请选 PNG 或 JPG 图片';
      if (!File(path).existsSync()) return '找不到这张图片';
      final problem = await checkImage?.call(path);
      if (problem != null) return problem;
      if (processing || _disposed) return null;
    }
    if (path == null && _image == null) return null;
    _image = path;
    imageVersion++;
    _notify();
    unawaited(_saveImage());
    return null;
  }

  Future<void> _saveImage() async {
    try {
      await settings?.setString(_imageKey, _image ?? '');
    } catch (_) {}
  }

  late WatermarkStyle _style = _loadStyle();
  WatermarkStyle get style => _style;

  WatermarkStyle _loadStyle() {
    try {
      final raw = settings?.getString(_styleKey);
      return raw == null ? const WatermarkStyle() : WatermarkStyle.fromJson(jsonDecode(raw));
    } catch (_) {
      return const WatermarkStyle();
    }
  }

  /// 改样式，立刻生效；[saveStyle] 才写进设置文件（拖滑块时不必每一下都写）。
  void setStyle(WatermarkStyle value) {
    if (value == _style) return;
    _style = value;
    _notify();
  }

  /// 把当前样式存下来，下次打开还是它。存不进去只影响“记住”，不影响这次使用。
  Future<void> saveStyle() async {
    try {
      await settings?.setString(_styleKey, jsonEncode(_style.toJson()));
    } catch (_) {}
  }

  /// 存下来的样式预设（记在设置里）。
  late List<WatermarkPreset> _presets = _loadPresets();
  List<WatermarkPreset> get presets => _presets;

  List<WatermarkPreset> _loadPresets() {
    try {
      final raw = settings?.getString(_presetsKey);
      return raw == null ? const [] : watermarkPresetsFromJson(jsonDecode(raw));
    } catch (_) {
      return const [];
    }
  }

  Future<void> _savePresets() async {
    try {
      await settings?.setString(_presetsKey, jsonEncode([for (final x in _presets) x.toJson()]));
    } catch (_) {}
  }

  /// 把现在的样式存成名叫 [name] 的预设（同名的换掉）。返回要提示用户的话，存好了返回 null。
  String? savePreset(String name) {
    if (_disposed) return null;
    final clean = watermarkPresetName(name);
    if (clean.isEmpty) return '给这套样式起个名字';
    final next = watermarkPresetsWith(_presets, WatermarkPreset(clean, _style));
    if (next == null) return '预设最多存 $kWatermarkPresetLimit 套，先删掉不用的';
    _presets = next;
    _notify();
    unawaited(_savePresets());
    return null;
  }

  /// 换上一套预设。
  void applyPreset(WatermarkPreset preset) {
    if (_disposed) return;
    setStyle(preset.style);
    unawaited(saveStyle());
  }

  void deletePreset(String name) {
    if (_disposed || !_presets.any((x) => x.name == name)) return;
    _presets = [
      for (final x in _presets)
        if (x.name != name) x,
    ];
    _notify();
    unawaited(_savePresets());
  }

  void Function(WatermarkBatchResult result)? onBatchFinished;

  List<WatermarkFile> get files => _files;
  bool get loading => _loading;
  int get totalSize => _files.fold(0, (s, f) => s + f.size);

  /// 有本页的任务还没结束（决定“停止处理”是否可点）。
  bool get processing =>
      _starting || (engine.queue?.jobs.any((s) => _jobIds.contains(s.job.id) && !s.isFinished) ?? false);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void setText(String value) {
    text = value;
    _notify();
  }

  /// 拖入文件或文件夹（文件夹会递归查找），替换当前列表，按文件名自然排序（与 4.0 相同）。
  ///
  /// 没找到可用视频时保留原来的列表（误拖进一张图片不会清空已选的视频）。
  Future<String?> handlePaths(List<String> paths) async {
    final executor = engine.executor;
    if (executor == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (processing || _disposed) return null;
    final scan = ++_scanId;
    _loading = true;
    _notify();
    try {
      final skippedDirs = <String>[];
      final videos = (await collectFiles(paths, skipped: skippedDirs)).where(isWatermarkVideo).toList()
        ..sort((a, b) => naturalCompare(p.basename(a), p.basename(b)));
      final infos = List<WatermarkFile?>.filled(videos.length, null);
      final unreadable = <String>[];
      var next = 0;
      Future<void> worker() async {
        while (next < videos.length && scan == _scanId && !_disposed) {
          final i = next++;
          final path = videos[i];
          try {
            final size = await File(path).length();
            final probe = await executor.probe(path);
            if (!probe.hasVideo) {
              unreadable.add(p.basename(path));
              continue;
            }
            infos[i] = WatermarkFile(
              path: path,
              size: size,
              duration: probe.duration == null ? null : probe.duration!.inMicroseconds / 1e6,
              width: probe.displayWidth,
              height: probe.displayHeight,
              videoDuration: probe.videoDuration,
              audioCodec: probe.audioCodec,
              fps: parseFrameRate(probe.frameRate),
              bitRate: probe.videoBitRate,
              videoCodec: probe.videoCodec,
              colorTransfer: probe.colorTransfer,
            );
          } catch (_) {
            unreadable.add(p.basename(path));
          }
        }
      }

      await Future.wait(List.generate(4, (_) => worker()));
      if (scan != _scanId || _disposed) return null;
      final found = infos.whereType<WatermarkFile>().toList();
      final notes = [
        if (skippedDirs.isNotEmpty) '${skippedDirs.length} 个文件夹无法读取，已跳过',
        if (unreadable.isNotEmpty)
          '${unreadable.take(3).join('、')}${unreadable.length > 3 ? ' 等 ${unreadable.length} 个' : ''}'
              '无法读取或没有画面，已跳过',
      ];
      if (found.isEmpty) return [...notes, '未找到支持的视频文件'].join('\n');
      _files = found;
      return notes.isEmpty ? null : notes.join('\n');
    } finally {
      if (scan == _scanId) {
        _loading = false;
        _notify();
      }
    }
  }

  void clear() {
    _scanId++;
    _loading = false;
    _files = const [];
    _notify();
  }

  /// 开始执行。返回需要提示用户的错误；正常开始时返回 null。
  Future<String?> start() async {
    final queue = engine.queue;
    if (engine.executor == null || queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (_loading) return '正在读取视频，请稍候';
    if (_files.isEmpty) return '请先拖入视频文件';
    final watermark = text.trim(), image = _image;
    if (image == null && watermark.isEmpty) return '请输入水印文字，或选一张水印图片';
    if (image != null && !File(image).existsSync()) return '水印图片找不到了，请重新选一张';
    if (processing) return null;

    final missing = _files.where((f) => !File(f.path).existsSync()).map((f) => f.name).toList();
    if (missing.isNotEmpty) return '找不到文件：${missing.take(3).join('、')}${missing.length > 3 ? ' 等' : ''}\n请重新拖入';

    _starting = true;
    _stopRequested = false;
    _notify();
    String? folder;
    var single = false;
    try {
      final now = _now();
      final base = _outputBase();
      final files = List.of(_files);
      single = files.length == 1;
      // 同一秒内连开两批时文件夹加 _2，两批不会写进同一个文件夹。
      folder = single ? base : await createUniqueFolder(p.join(base, watermarkBatchFolder(now)));
      if (single) await Directory(folder).create(recursive: true);
      final planner = OutputPlanner(outputRoot: folder, exists: outputTaken(queue));
      final plan = await engine.encodePlan();
      // 这一批用开始时的样式：处理中途再改样式，不会前后两半不一样。
      final style = _style;

      final jobs = <FfmpegJob>[];
      for (final f in files) {
        if (_stopRequested || _disposed) break;
        // 与 4.0 相同：多个视频都放进同一个文件夹，不保留子目录；同名的加 [1]、[2]。
        final output = planner.plan(
          input: f.path,
          baseDir: p.dirname(f.path),
          baseName: single
              ? p.basenameWithoutExtension(watermarkSingleName(f.path, now))
              : watermarkBatchBaseName(f.path),
          extension: watermarkOutputExtension(f.path),
        );
        final png = await overlay(watermark, f.width ?? 1080, f.height ?? 1920, style, image: image);
        final seed = _random.nextInt(100000);
        // 原片是 HDR：能出 HDR 成片就保留，否则转成普通画面。
        final hdr = engine.hdrFor(plan, f.colorTransfer, keep: true);
        final rate = engine.videoRate(
          plan,
          width: f.width ?? 1080,
          height: f.height ?? 1920,
          fps: f.fps,
          bitRate: f.bitRate,
          codec: f.videoCodec,
          hdr: hdr.keep,
        );
        final copyAudio = watermarkCanCopyAudio(f.audioCodec, output);
        List<String> args(H264Encoder e, VideoRate rate, {required bool copyAudio}) => watermarkArgs(
          input: f.path,
          overlayPng: png,
          output: output,
          encoder: e,
          seed: seed,
          style: style,
          copyAudio: copyAudio,
          rate: rate,
          toSdr: hdr.toSdr,
          // 保留 HDR 时水印图按色彩科学换到 HDR（要 zscale，和“转成普通画面”是同一个条件）。
          exactHdrColor: plan.toSdr,
        );
        // 硬件编码失败或音频无法直接拷贝时，改用 CPU 编码 + AAC 音频重试。
        JobArgs both(VideoRate rate) => (
          args: args(hdr.encoder, rate, copyAudio: copyAudio),
          fallbackArgs: args(H264Encoder.x264, rate, copyAudio: false),
        );
        final plain = both(rate);
        jobs.add(
          FfmpegJob(
            title: f.name,
            group: '水印',
            outputPath: output,
            duration: f.duration == null ? null : Duration(microseconds: (f.duration! * 1e6).round()),
            args: plain.args,
            fallbackArgs: plain.fallbackArgs,
            // 轮到它时先试编几小段估成片大小：会比原片大出一截的改成按上限编。
            prepare: (cancel) async => both(
              await engine.sampled(
                rate,
                path: f.path,
                duration: f.videoDuration ?? f.duration,
                crf: 20,
                cancel: cancel,
              ),
            ),
          ),
        );
      }
      if (_stopRequested || _disposed || jobs.isEmpty) {
        if (!single) await removeIfEmpty(folder);
        return _disposed ? null : '已停止处理';
      }
      _jobIds
        ..clear()
        ..addAll(jobs.map((j) => j.id));
      final batchFolder = folder;
      final batchSingle = single;
      _batchSubs.add(
        watchBatch(queue, jobs, (states) async {
          final outputs = [
            for (final s in states)
              if (s.status == JobStatus.succeeded) s.outputPath,
          ];
          if (!batchSingle && outputs.isEmpty) await removeIfEmpty(batchFolder);
          if (_disposed) return;
          onBatchFinished?.call(
            WatermarkBatchResult(
              outputs: outputs,
              failed: states.where((s) => s.status == JobStatus.failed).length,
              cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
              cpuFallback: states.where((s) => s.status == JobStatus.succeeded && s.usedFallback).length,
              outputFolder: batchFolder,
              single: batchSingle,
              errors: batchErrors(states),
            ),
          );
          _notify();
        }),
      );
      queue.addAll(jobs);
      return null;
    } catch (e) {
      if (folder != null && !single) await removeIfEmpty(folder);
      return '启动失败：${'$e'.replaceFirst('Bad state: ', '')}';
    } finally {
      _starting = false;
      _notify();
    }
  }

  /// 停止处理：取消本页所有未完成的任务，已写了一半的文件由队列删除；还在准备时不再入队。
  void stop() {
    if (_starting) _stopRequested = true;
    engine.queue?.cancelMany(_jobIds);
  }

  /// 给第 [index] 个视频随机挑一帧、挑一个“随机”位置。
  WatermarkPreviewSpot newPreviewSpot(int index) {
    final f = _files[index];
    // 截帧时间不能超过画面本身的时长（音轨比画面长时容器时长更长），离结尾留 0.5 秒。
    final duration = f.videoDuration ?? f.duration ?? 0;
    return WatermarkPreviewSpot(
      index: index,
      seconds: duration > 1 ? _random.nextDouble() * (duration - 0.5) : 0.0,
      x: _random.nextDouble(),
      y: _random.nextDouble(),
    );
  }

  int _previewSerial = 0;
  Future<void>? _sweeping;

  /// 最近交出去的预览图：界面上可能还显示着倒数第二张，所以留两张，更早的删掉。
  final List<String> _previewShown = [];

  /// 预览：在 [spot] 那一帧上按当前样式叠水印，返回预览图路径。
  ///
  /// 第一次先从视频里截出那一帧（缩到预览尺寸）；之后调样式只在这张图上重新叠，不再读视频，所以跟手。
  /// [cancel] 只管这一次叠图（又有新的预览时取消）；截帧跟着 [spot] 走，见 [releaseSpot]。
  /// 每次请求只删自己写的文件，不扫目录：晚到的旧请求不会删掉新请求刚写的图。
  ///
  /// [actualView] 不为空时是“看原大小”：给出预览框的实际像素，返回成片大小的画面里对着水印的那一块。
  Future<String> preview(WatermarkPreviewSpot spot, {CancelToken? cancel, (int, int)? actualView}) async {
    final executor = engine.executor;
    if (executor == null) throw StateError(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (spot.index >= _files.length) throw StateError('视频已不在列表里');
    final f = _files[spot.index];
    final style = _style;
    final watermark = text.trim(), image = _image;
    final full = actualView != null;
    bool cancelled() => (cancel?.isCancelled ?? false) || spot.cancel.isCancelled;

    await _previewDir.create(recursive: true);
    // 上次运行留下的（比如出图到一半退出）开头清一次；同时来的几个请求都等它清完，不然会删掉别人刚写的图。
    await (_sweeping ??= _sweepPreviewDir());
    final serial = ++_previewSerial;
    await (full
        ? spot.grabbingFull ??= _grabFrame(executor, spot, f, full: true)
        : spot.grabbing ??= _grabFrame(executor, spot, f, full: false));
    if (cancelled()) throw StateError('已取消');
    final frame = full ? spot.fullFrame! : spot.frame!;
    final width = full ? spot.fullWidth : spot.width, height = full ? spot.fullHeight : spot.height;
    final png = await overlay(
      watermark,
      width,
      height,
      style,
      // 原大小的那张就是成片的尺寸，不用再按比例缩。
      sourceWidth: full ? width : f.width ?? width,
      sourceHeight: full ? height : f.height ?? height,
      image: image,
    );
    if (cancelled()) throw StateError('已取消');
    final out = p.join(_previewDir.path, 'preview_${DateTime.now().microsecondsSinceEpoch}_$serial.png');
    var delivered = false;
    try {
      final result = await executor.run(
        watermarkPreviewArgs(
          frame: frame,
          overlayPng: png,
          output: out,
          x: spot.x,
          y: spot.y,
          style: style,
          crop: actualView == null
              ? null
              : watermarkZoomCrop(
                  style: style,
                  frameWidth: width,
                  frameHeight: height,
                  viewWidth: actualView.$1,
                  viewHeight: actualView.$2,
                  x: spot.x,
                  y: spot.y,
                ),
        ),
        cancel: cancel,
      );
      if (cancelled()) throw StateError('已取消');
      if (!result.ok || !File(out).existsSync()) throw StateError(_previewError(result));
      delivered = true;
    } finally {
      if (!delivered) await _delete(out);
    }
    _previewShown.add(out);
    while (_previewShown.length > 2) {
      await _delete(_previewShown.removeAt(0));
    }
    return out;
  }

  Future<void> _grabFrame(
    MediaExecutor executor,
    WatermarkPreviewSpot spot,
    WatermarkFile f, {
    required bool full,
  }) async {
    final frame = p.join(
      _previewDir.path,
      'frame_${full ? 'full_' : ''}${DateTime.now().microsecondsSinceEpoch}_$_previewSerial.png',
    );
    var ok = false;
    try {
      // 预览图是普通图片：HDR 的原片先转成普通画面，不然看着发灰。
      final toSdr = await engine.toSdrUsable() ? HdrTransfer.of(f.colorTransfer) : null;
      Future<RunResult> grab(double at) => executor.run(
        watermarkPreviewFrameArgs(input: f.path, output: frame, seconds: at, fullSize: full, toSdr: toSdr),
        cancel: spot.cancel,
      );
      var result = await grab(spot.seconds);
      // 时间戳不规整的文件（部分 FLV、TS）跳到后面可能取不到帧：FFmpeg 正常退出但没写出图片，改从开头取。
      if (result.ok && !File(frame).existsSync() && spot.seconds > 0 && !spot.cancel.isCancelled) {
        result = await grab(0);
      }
      if (spot.cancel.isCancelled) throw StateError('已取消');
      if (!result.ok || !File(frame).existsSync()) throw StateError(_previewError(result));
      // 水印图按底图实际的尺寸画；读不出来（不该发生）时按探测到的尺寸估。
      final head = await File(frame).openRead(0, 24).fold<List<int>>([], (all, chunk) => all..addAll(chunk));
      final (w, h) = pngSize(head) ?? (f.width ?? 1080, f.height ?? 1920);
      if (full) {
        spot
          ..fullFrame = frame
          ..fullWidth = w
          ..fullHeight = h;
      } else {
        spot
          ..frame = frame
          ..width = w
          ..height = h;
      }
      ok = true;
    } finally {
      if (!ok) {
        await _delete(frame);
        // 失败了下次再截（比如文件暂时读不了）；已取消的 spot 不会再用。
        full ? spot.grabbingFull = null : spot.grabbing = null;
      }
    }
  }

  /// 不再用这个 spot（换一帧、换视频、关对话框）：结束还在截帧的 FFmpeg，删掉它的底图。
  Future<void> releaseSpot(WatermarkPreviewSpot spot) async {
    spot.cancel.cancel();
    for (final task in [spot.grabbing, spot.grabbingFull]) {
      try {
        await task;
      } catch (_) {}
    }
    final frames = [spot.frame, spot.fullFrame];
    spot
      ..frame = null
      ..fullFrame = null;
    for (final frame in frames) {
      if (frame != null) await _delete(frame);
    }
  }

  /// 预览面板打开一次算一场，返回这一场的编号，收起时交给 [clearPreviews]。
  int openPreviews() => ++_previewSession;
  int _previewSession = 0;

  bool get disposed => _disposed;

  /// 预览框关了：交出去的预览图都不用了。
  /// [session] 不是最新的一场时不清：面板收起后马上又打开，旧面板晚到的清理不能删掉新面板正在看的图。
  Future<void> clearPreviews([int? session]) async {
    if (session != null && session != _previewSession) return;
    final old = List.of(_previewShown);
    _previewShown.clear();
    for (final path in old) {
      await _delete(path);
    }
  }

  static String _previewError(RunResult result) {
    final reason = result.log.split('\n').map((l) => l.trim()).lastWhere((l) => l.isNotEmpty, orElse: () => '');
    // FFmpeg 的原话是英文，用户看不懂：界面上只说怎么办，原话留在调试输出里。
    if (reason.isNotEmpty) debugPrint('水印预览失败：$reason');
    return '这一帧没能出预览，点“换一帧”或换个视频试试';
  }

  static Future<void> _delete(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _sweepPreviewDir() async {
    try {
      final entries = await _previewDir.list().toList();
      for (final e in entries) {
        final name = p.basename(e.path);
        if (e is File && (name.startsWith('frame_') || name.startsWith('preview_'))) await _delete(e.path);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _scanId++;
    for (final sub in _batchSubs) {
      sub.cancel();
    }
    super.dispose();
  }
}

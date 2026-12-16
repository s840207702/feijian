import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 一次分割的参数，对应 4.0 两个设置对话框里的选项。
class SplitOptions {
  const SplitOptions.duration({required int this.minSeconds, required int this.maxSeconds, this.randomSpeed = false})
    : mode = SplitMode.duration,
      sensitivity = ShotSensitivity.medium;

  const SplitOptions.shot({this.randomSpeed = false, this.sensitivity = ShotSensitivity.medium})
    : mode = SplitMode.shot,
      minSeconds = null,
      maxSeconds = null;

  /// 按镜头分割的灵敏度（5.0 新增）。
  final ShotSensitivity sensitivity;

  final SplitMode mode;
  final int? minSeconds;
  final int? maxSeconds;
  final bool randomSpeed;
}

/// 一批分割全部结束后的结果。
class SplitBatchResult {
  const SplitBatchResult({
    required this.outputFolder,
    required this.outputs,
    required this.failed,
    required this.cancelled,
    required this.encoder,
    this.losslessClips = 0,
    this.cpuFallbackClips = 0,
    this.notes = const [],
    this.input,
    this.export,
    this.errors = const [],
  });

  /// 失败的文件和原因（完成提示里直接写出来）。
  final List<BatchError> errors;

  final String outputFolder;
  final List<String> outputs;
  final int failed;
  final int cancelled;
  final H264Encoder encoder;

  /// 用无损快切（不重新编码）成功生成的片段数；快切失败后改为重新编码的不算。
  final int losslessClips;

  /// 硬件编码失败、改用 CPU 编码成功的片段数。
  final int cpuFallbackClips;

  /// 准备阶段需要告诉用户的情况，例如“采访.mp4：比最短时长还短，已跳过”。
  final List<String> notes;

  /// 这一批开始时的导入 / 导出选择（导出为 null 表示用的是桌面）。
  final String? input;
  final String? export;
}

/// 分割页的状态和流程：选导入/导出 → 读视频 →（镜头检测）→ 规划片段 → 入队。
///
/// 只做编排；分段规则和命令都在 feijian_core。
class SplitController extends ChangeNotifier {
  SplitController(this.engine, {String Function()? defaultExport, DateTime Function()? now, Random? random})
    : _defaultExport = defaultExport ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now,
      _random = random ?? Random();

  final EngineService engine;
  final String Function() _defaultExport;
  final DateTime Function() _now;
  final Random _random;

  String? _input;
  bool _inputIsDir = false;
  String? _export;
  bool _preparing = false;
  bool _disposed = false;
  String? _status;
  double? _statusProgress;
  CancelToken? _prepareToken;
  final List<StreamSubscription<List<JobState>>> _batchSubs = [];

  /// 整批结束时调用（4.0 会弹出“处理完成”）。
  void Function(SplitBatchResult result)? onBatchFinished;

  String? get input => _input;
  bool get inputIsDir => _inputIsDir;
  String? get export => _export;

  /// 正在读取视频、检测镜头。
  bool get preparing => _preparing;

  /// 准备阶段的提示，例如“正在检测镜头 2/5：采访.mp4”。
  String? get status => _status;
  double? get statusProgress => _statusProgress;

  /// 设置导入：视频文件或文件夹。返回错误提示，成功时返回 null。
  String? setInput(String path) {
    if (FileSystemEntity.isDirectorySync(path)) {
      _input = path;
      _inputIsDir = true;
    } else if (File(path).existsSync()) {
      if (!isSplitVideo(path)) return '请拖入有效的视频文件！';
      _input = path;
      _inputIsDir = false;
    } else {
      return '请拖入有效的文件或文件夹！';
    }
    _notify();
    return null;
  }

  /// 设置导出文件夹。返回错误提示，成功时返回 null。
  String? setExport(String path) {
    if (!FileSystemEntity.isDirectorySync(path)) return '请拖入有效的文件夹！';
    _export = path;
    _notify();
    return null;
  }

  /// 4.0 分割完成后清空两个拖放区。
  void reset() {
    _input = null;
    _inputIsDir = false;
    _export = null;
    _notify();
  }

  /// 一批完成后清空拖放区，但用户在处理期间已经换了导入或导出（准备下一批）时保留新的选择。
  void resetAfter(SplitBatchResult r) {
    if (_input == r.input && _export == r.export) reset();
  }

  void cancelPreparing() => _prepareToken?.cancel();

  /// 已经排进队列、还没做完的片段（只算本页的，停止时只停这些，不碰别的页的任务）。
  final Set<String> _encodingIds = {};

  /// 片段正在出（准备完、交给队列以后）。
  bool get encoding => _encodingIds.isNotEmpty;

  /// 停止出片段：没做完的都取消（写了一半的由队列删掉），做好的留着；完成提示里写取消了几个（审查 R12）。
  void stopEncoding() => engine.queue?.cancelMany(_encodingIds);

  /// 文件夹只取第一层的视频（与 4.0 相同），按文件名自然排序。
  List<String> _videos() {
    final input = _input!;
    if (!_inputIsDir) return [input];
    final files = Directory(input)
        .listSync(followLinks: false)
        .whereType<File>()
        .map((f) => f.path)
        .where((path) => isSplitVideo(path) && !p.basename(path).startsWith('.'))
        .toList();
    return files..sort((a, b) => naturalCompare(p.basename(a), p.basename(b)));
  }

  /// 开始分割。返回需要提示用户的错误；正常开始时返回 null。
  Future<String?> start(SplitOptions options) async {
    final executor = engine.executor;
    final queue = engine.queue;
    if (executor == null || queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (_preparing) return null;
    if (_input == null) return '请先选择导入文件夹或视频文件！';
    if (!FileSystemEntity.isDirectorySync(_input!) && !File(_input!).existsSync()) return '导入路径不存在！';
    final exportRoot = _export ?? _defaultExport();
    if (!Directory(exportRoot).existsSync()) return '导出路径不存在！';
    final selection = (input: _input, export: _export);

    final token = CancelToken();
    _prepareToken = token;
    _setPreparing(true, '正在准备…');
    String? outputFolder;
    try {
      final videos = _videos();
      if (videos.isEmpty) return '文件夹里没有可分割的视频';

      // 同一秒内连开两批时自动加 _2，不会写进同一个文件夹。
      outputFolder = await createUniqueFolder(p.join(exportRoot, splitFolderName(options.mode, _now())));
      final plan = await engine.encodePlan();
      final encoder = plan.encoder;
      final planner = OutputPlanner(outputRoot: outputFolder, exists: (path) => File(path).existsSync());
      final jobs = <FfmpegJob>[];
      final losslessIds = <String>{};
      final notes = <String>[];

      for (final (i, video) in videos.indexed) {
        if (token.isCancelled) break;
        final name = p.basename(video);
        final ProbeResult probe;
        try {
          probe = await executor.probe(video);
        } catch (_) {
          notes.add('$name：无法读取，已跳过');
          continue;
        }
        // 按画面的时长切：声音比画面长时，按整个文件的时长切会切出只有声音的片段（审查 R04）。
        final container = (probe.duration?.inMicroseconds ?? 0) / 1e6;
        final picture = probe.videoDuration;
        final seconds = picture != null && picture > 0 && (container <= 0 || picture < container) ? picture : container;
        if (!probe.hasVideo || seconds <= 0) {
          notes.add('$name：没有画面或读不到时长，已跳过');
          continue;
        }
        if (container - seconds > 1) {
          notes.add('$name：声音比画面长 ${_secondsLabel(container - seconds)}，只分到画面结束的地方');
        }

        List<Segment> segments;
        Keyframes? keyframes;
        if (options.mode == SplitMode.duration) {
          final min = options.minSeconds!.toDouble(), max = options.maxSeconds!.toDouble();
          final durations = randomDurations(seconds, min, max, _random);
          if (durations.isEmpty) {
            notes.add('$name：只有 ${_secondsLabel(seconds)}，比最短时长还短，已跳过');
            continue;
          }
          segments = segmentsFromDurations(durations);
          // 不变速时尝试无损快切：在关键帧上随机挑切点，画面直接拷贝。关键帧太稀或不是 H.264 时照常重新编码。
          if (!options.randomSpeed && executor is KeyframeReader && canLosslessCut(videoCodec: probe.videoCodec)) {
            _setPreparing(true, '正在读取关键帧 ${i + 1}/${videos.length}：$name');
            try {
              final k = await (executor as KeyframeReader).keyframes(video);
              // 关键帧的时间从文件开头算，画面晚一点才开始时，结尾也要往后挪这么多。
              final end = probe.videoStartOffset + seconds;
              final snapped = randomKeyframeSegments(
                keyframes: k.times,
                total: container > 0 && end > container ? container : end,
                min: min,
                max: max,
                rng: _random,
              );
              if (snapped != null) {
                segments = snapped;
                keyframes = k;
              }
            } catch (_) {
              // 读不到关键帧就重新编码。
            }
          }
        } else {
          final shots = await _detectShots(
            executor,
            video,
            probe,
            seconds,
            options.sensitivity,
            token,
            '${i + 1}/${videos.length}',
          );
          if (token.isCancelled) break;
          if (shots == null) {
            notes.add('$name：镜头检测失败，已跳过');
            continue;
          }
          segments = shots.isNotEmpty ? shots : intervalSegments(seconds);
          if (segments.isEmpty) {
            notes.add('$name：只有 ${_secondsLabel(seconds)}，太短，已跳过');
            continue;
          }
          if (shots.isEmpty) notes.add('$name：没检测到镜头切换，已按固定间隔切成 ${segments.length} 段');
        }
        if (token.isCancelled) break;

        // 成片码率的依据：按画质编，不比原片大出一截。无损分割只在拷贝失败退回重新编码时用到，不用先试编。
        // 原片是 HDR：能出 HDR 成片就保留，否则转成普通画面。
        final hdr = engine.hdrFor(plan, probe.colorTransfer, keep: true);
        final rate = engine.videoRate(
          plan,
          width: probe.displayWidth ?? 1920,
          height: probe.displayHeight ?? 1080,
          fps: parseFrameRate(probe.frameRate),
          bitRate: probe.videoBitRate,
          codec: probe.videoCodec,
          hdr: hdr.keep,
        );
        if (token.isCancelled) break;
        // 同一个视频的各段共用一次试编：第一段开始时估，其他段等它的结果。
        Future<VideoRate>? sampling;
        Future<VideoRate> sampledRate(CancelToken cancel) =>
            sampling ??= engine.sampled(rate, path: video, duration: probe.videoDuration ?? seconds, cancel: cancel);

        for (final (n, segment) in segments.indexed) {
          final output = planner.plan(
            input: video,
            baseDir: p.dirname(video),
            baseName: segmentBaseName(video, options.mode, n + 1),
            extension: '.mp4',
          );
          final speed = keyframes != null ? 1.0 : randomSpeed(options.randomSpeed, _random);
          List<String> args(H264Encoder e, [VideoRate? r]) => subclipArgs(
            input: video,
            segment: segment,
            output: output,
            encoder: e,
            speed: speed,
            hasAudio: probe.hasAudio,
            fps: parseFrameRate(probe.frameRate),
            startOffset: probe.videoStartOffset,
            rate: r ?? rate,
            toSdr: hdr.toSdr,
          );
          final title = '${p.basenameWithoutExtension(video)} · 第 ${n + 1} 段';
          final duration = Duration(microseconds: (segment.duration / speed * 1e6).round());
          if (keyframes != null) {
            final last = n == segments.length - 1;
            final job = FfmpegJob(
              title: title,
              group: name,
              outputPath: output,
              duration: duration,
              args: copySubclipArgs(
                input: video,
                segment: segment,
                output: output,
                hasAudio: probe.hasAudio,
                frames: last ? null : keyframes.framesBetween(segment.start, segment.end),
              ),
              // 拷贝失败（少见的封装问题）时改为重新编码这一段。
              fallbackArgs: args(H264Encoder.x264),
            );
            losslessIds.add(job.id);
            jobs.add(job);
            continue;
          }
          jobs.add(
            FfmpegJob(
              title: title,
              group: name,
              outputPath: output,
              duration: duration,
              args: args(hdr.encoder),
              // 4.0：硬件编码失败时自动退回 CPU 编码。
              fallbackArgs: hdr.encoder.isHardware ? args(H264Encoder.x264) : null,
              prepare: (cancel) async {
                final r = await sampledRate(cancel);
                return (
                  args: args(hdr.encoder, r),
                  fallbackArgs: hdr.encoder.isHardware ? args(H264Encoder.x264, r) : null,
                );
              },
            ),
          );
        }
      }

      if (token.isCancelled) {
        await removeIfEmpty(outputFolder);
        return '已取消';
      }
      if (jobs.isEmpty) {
        await removeIfEmpty(outputFolder);
        return notes.isEmpty ? '没有可分割的片段' : notes.take(3).join('\n');
      }

      _watchBatch(queue, jobs, outputFolder, encoder, losslessIds, notes, selection);
      queue.addAll(jobs);
      _notify();
      return null;
    } catch (e) {
      if (outputFolder != null) await removeIfEmpty(outputFolder);
      return '分割失败：$e';
    } finally {
      _prepareToken = null;
      _setPreparing(false, null);
    }
  }

  static String _secondsLabel(double s) => '${s.toStringAsFixed(s < 10 ? 1 : 0)} 秒';

  /// 按镜头检测，返回切好的片段；没检测到切换时返回空列表（由调用方按固定间隔切），检测出错时返回 null。
  ///
  /// 执行器能逐帧输出画面时用 5.0 的 [ShotDetector]（不限时长）；否则退回 FFmpeg 场景分数。
  Future<List<Segment>?> _detectShots(
    MediaExecutor executor,
    String video,
    ProbeResult probe,
    double seconds,
    ShotSensitivity sensitivity,
    CancelToken token,
    String counter,
  ) async {
    _setPreparing(true, '正在检测镜头 $counter：${p.basename(video)}', 0);
    if (executor is FrameStreamer) {
      final (w, h) = shotFrameSize(probe.width ?? 0, probe.height ?? 0);
      final fps = shotDetectFps(probe.frameRate);
      final detector = ShotDetector(width: w, height: h, fps: fps, sensitivity: sensitivity);
      final expected = max(1.0, seconds * fps);
      var lastReport = 0;
      final result = await (executor as FrameStreamer).streamFrames(
        shotFrameArgs(video, width: w, height: h, fps: fps),
        frameBytes: w * h * 3,
        cancel: token,
        onFrame: (frame) {
          detector.addFrame(frame);
          if (detector.frameCount - lastReport >= 30) {
            lastReport = detector.frameCount;
            _setPreparing(true, _status, (detector.frameCount / expected).clamp(0.0, 1.0));
          }
        },
      );
      if (!result.ok) return null;
      return shotSegments(sceneTimes: detector.finish(), duration: seconds);
    }
    final lines = <String>[];
    final result = await executor.run(
      sceneDetectArgs(video),
      totalDuration: Duration(microseconds: (seconds * 1e6).round()),
      onProgress: (v) => _setPreparing(true, _status, v),
      onLog: lines.add,
      cancel: token,
    );
    if (!result.ok) return null;
    return shotSegments(sceneTimes: parseSceneTimes(lines), duration: seconds);
  }

  void _watchBatch(
    JobQueue queue,
    List<FfmpegJob> jobs,
    String outputFolder,
    H264Encoder encoder,
    Set<String> losslessIds,
    List<String> notes,
    ({String? input, String? export}) selection,
  ) {
    late final StreamSubscription<List<JobState>> sub;
    _encodingIds.addAll(jobs.map((j) => j.id));
    sub = watchBatch(queue, jobs, (states) {
      _batchSubs.remove(sub);
      _encodingIds.removeAll(jobs.map((j) => j.id));
      _notify();
      unawaited(_finishBatch(states, outputFolder, encoder, losslessIds, notes, selection));
    });
    _batchSubs.add(sub);
  }

  Future<void> _finishBatch(
    List<JobState> states,
    String outputFolder,
    H264Encoder encoder,
    Set<String> losslessIds,
    List<String> notes,
    ({String? input, String? export}) selection,
  ) async {
    final ok = states.where((s) => s.status == JobStatus.succeeded).toList();
    final outputs = [for (final s in ok) s.outputPath];
    if (outputs.isEmpty) await removeIfEmpty(outputFolder);
    if (_disposed) return;
    onBatchFinished?.call(
      SplitBatchResult(
        outputFolder: outputFolder,
        outputs: outputs,
        failed: states.where((s) => s.status == JobStatus.failed).length,
        cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
        encoder: encoder,
        losslessClips: ok.where((s) => losslessIds.contains(s.job.id) && !s.usedFallback).length,
        cpuFallbackClips: ok.where((s) => !losslessIds.contains(s.job.id) && s.usedFallback).length,
        notes: notes,
        input: selection.input,
        export: selection.export,
        errors: batchErrors(states),
      ),
    );
  }

  void _setPreparing(bool value, String? status, [double? progress]) {
    _preparing = value;
    _status = status;
    _statusProgress = progress;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _prepareToken?.cancel();
    for (final sub in _batchSubs) {
      sub.cancel();
    }
    super.dispose();
  }
}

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

/// 一批混剪结束后的结果。
class MontageBatchResult {
  const MontageBatchResult({
    required this.outputFolder,
    required this.outputs,
    required this.failed,
    required this.cancelled,
    required this.encoder,
    this.cpuFallback = 0,
    this.selection,
    this.mode = MontageMode.classic,
    this.skippedSeconds = 0,
    this.sourceCount = 0,
    this.batchId = 0,
    this.errors = const [],
  });

  /// 失败的文件和原因（完成提示里直接写出来）。
  final List<BatchError> errors;

  final String outputFolder;
  final List<String> outputs;
  final int failed;
  final int cancelled;
  final H264Encoder encoder;

  /// 硬件编码失败、改用 CPU 编码成功的成片条数。
  final int cpuFallback;

  /// 这一批用的混剪方式。
  final MontageMode mode;

  /// 穿插混剪时跳过的黑场、静止画面一共多少秒。
  final double skippedSeconds;

  /// 这一批用到了几个素材。
  final int sourceCount;

  /// 第几次点“开始混剪”。完成时如果已经又开始了新的一批，就不清空界面。
  final int batchId;

  /// 这一批开始时的素材目录 / 导出目录 / 单条时长。
  final ({String? source, String? export, String target})? selection;
}

/// 一个素材分析出来的镜头和废片段。
typedef _Analysis = ({List<double> cuts, List<Segment> waste});

/// 混剪页的状态和流程：拖入素材目录 → 读取素材时长 → 填单条时长 →（穿插时先分析镜头）→ 规划成片 → 入队 → 整批结束。
///
/// 只做编排；素材筛选、成片规划、FFmpeg 命令都在 feijian_core。
class MontageController extends ChangeNotifier {
  MontageController(this.engine, {String Function()? defaultExport, DateTime Function()? now, Random? random})
    : _defaultExport = defaultExport ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now,
      _random = random ?? Random();

  final EngineService engine;
  final String Function() _defaultExport;
  final DateTime Function() _now;
  final Random _random;

  String? _source;
  String? _export;
  List<MontageClip>? _clips;
  List<String> _unreadable = const [];
  bool _scanning = false;
  int _scanId = 0;
  bool _starting = false;
  bool _disposed = false;

  /// 已经分析过的素材（路径 → 镜头和废片段）；换素材目录时清空，同一批素材改参数重来不用再分析。
  final Map<String, _Analysis> _analysis = {};
  CancelToken? _analysisToken;
  String? _status;
  double? _progress;
  int _batchId = 0;
  int _startedCount = 0;
  final List<StreamSubscription<List<JobState>>> _batchSubs = [];

  /// 4.0 默认乱序合成、不静音。
  MontageOrder order = MontageOrder.random;
  bool mute = false;

  /// 5.13：默认穿插（按镜头取段、跨素材穿插、画面不重复）。
  MontageMode mode = MontageMode.smart;
  MontagePace pace = MontagePace.medium;

  /// 穿插时跳过黑场和静止画面。
  bool skipWaste = true;
  MontageFill fill = MontageFill.blur;

  /// 单条时长输入框的内容。
  String targetText = '';

  void Function(MontageBatchResult result)? onBatchFinished;

  String? get source => _source;
  String? get export => _export;
  bool get scanning => _scanning;
  bool get starting => _starting;

  /// 正在分析镜头时的说明和进度（0～1）；其他时候为 null。
  String? get status => _status;
  double? get progress => _progress;
  bool get analyzing => _analysisToken != null;

  /// 最近一次 [start] 实际排进队列的成片条数（出错或取消时为 0）。
  int get startedCount => _startedCount;

  /// 素材总时长（秒）；还没读完时为 null。
  double? get totalSeconds => _clips?.fold<double>(0, (s, c) => s + c.duration);
  int get clipCount => _clips?.length ?? 0;

  /// 读不出时长、被跳过的素材文件名。
  List<String> get unreadable => _unreadable;

  /// 读不出的素材里，过一会儿可能就好的（被占用、硬盘没响应）隔多久再读一次。
  @visibleForTesting
  static Duration retryDelay = const Duration(seconds: 1);

  double? get targetSeconds {
    final v = double.tryParse(targetText.trim());
    return v == null || !v.isFinite || v <= 0 ? null : v;
  }

  /// 4.0 的“可合成数量”。单条时长不到 [kMontageMinTarget] 时为 0。
  int get count {
    final total = totalSeconds, target = targetSeconds;
    if (total == null || target == null || target < kMontageMinTarget) return 0;
    // 穿插：这批素材分析过了，就按去掉废片段、让出切换点之后的时长算。
    final clips = _clips;
    if (mode == MontageMode.smart && clips != null && clips.every((c) => _analysis.containsKey(c.path))) {
      return smartMontageCount(_sources(clips, skipWaste), target);
    }
    return montageCount(total, target);
  }

  List<MontageSource> _sources(List<MontageClip> clips, bool skipWaste) => [
    for (final c in clips)
      MontageSource(
        c,
        usableRanges(
          duration: c.duration,
          shots: shotsFromCuts(_analysis[c.path]?.cuts ?? const [], c.duration),
          waste: skipWaste ? _analysis[c.path]?.waste ?? const [] : const [],
        ),
      ),
  ];

  void setTarget(String text) {
    targetText = text;
    _notify();
  }

  void setOrder(MontageOrder value) {
    order = value;
    _notify();
  }

  void setMute(bool value) {
    mute = value;
    _notify();
  }

  void setOptions({MontageMode? mode, MontagePace? pace, bool? skipWaste, MontageFill? fill}) {
    this.mode = mode ?? this.mode;
    this.pace = pace ?? this.pace;
    this.skipWaste = skipWaste ?? this.skipWaste;
    this.fill = fill ?? this.fill;
    _notify();
  }

  /// 停掉正在进行的镜头分析（“开始混剪”随之结束，不出片）。
  void cancelAnalysis() => _analysisToken?.cancel();

  /// 已经排进队列、还没做完的成片（只算本页的）。
  final Set<String> _encodingIds = {};

  /// 成片正在出（分析完、交给队列以后）。
  bool get encoding => _encodingIds.isNotEmpty;

  /// 停止出成片：没做完的取消，做好的留着（审查 R12）。
  void stopEncoding() => engine.queue?.cancelMany(_encodingIds);

  /// 素材目录第一层和一级子目录里的文件（相对路径）。只看这两层，不往深处遍历；
  /// 某个子目录读不了（没有权限、外接盘断开）时跳过它，并记下名字。
  Future<(List<String>, List<String>)> _listTwoLevels(String root) async {
    final files = <String>[], unreadableDirs = <String>[];
    Future<void> listDir(String dir, {required bool descend}) async {
      try {
        await for (final entity in Directory(dir).list(followLinks: false)) {
          if (entity is File) {
            files.add(p.relative(entity.path, from: root));
          } else if (entity is Directory && descend && !p.basename(entity.path).startsWith('.')) {
            await listDir(entity.path, descend: false);
          }
        }
      } on FileSystemException {
        unreadableDirs.add(dir == root ? p.basename(root) : p.relative(dir, from: root));
      }
    }

    await listDir(root, descend: true);
    return (files, unreadableDirs);
  }

  /// 设置素材目录并在后台读取所有素材的时长。返回错误提示，成功时返回 null。
  Future<String?> setSource(String path) async {
    if (!FileSystemEntity.isDirectorySync(path)) return '请拖入素材目录而不是文件';
    final executor = engine.executor;
    if (executor == null) return engine.unavailableReason ?? 'FFmpeg 不可用';

    final id = ++_scanId;
    cancelAnalysis();
    _analysis.clear();
    _source = path;
    _clips = null;
    _unreadable = const [];
    _scanning = true;
    _notify();

    try {
      final (relative, unreadableDirs) = await _listTwoLevels(path);
      if (id != _scanId) return null;
      final files = selectMontageFiles(relative);
      final clips = <MontageClip>[];
      var problems = <String, ProbeProblem>{};
      Future<void> read(String rel) async {
        final full = p.join(path, rel);
        try {
          final probe = await executor.probe(full);
          // 可用时长取视频流本身的时长：音轨比画面长时，多出来的部分没有画面可取。
          final seconds = probe.videoDuration ?? (probe.duration?.inMicroseconds ?? 0) / 1e6;
          if (!probe.hasVideo || seconds <= 0) {
            problems[rel] = probe.hasVideo ? ProbeProblem.noDuration : ProbeProblem.noPicture;
            return;
          }
          clips.add(
            MontageClip(
              path: full,
              relativePath: rel,
              duration: seconds,
              width: probe.displayWidth,
              height: probe.displayHeight,
              hasAudio: probe.hasAudio,
              bitRate: probe.videoBitRate,
              codec: probe.videoCodec,
              hdr: HdrTransfer.of(probe.colorTransfer),
              startOffset: probe.videoStartOffset,
            ),
          );
        } catch (e) {
          problems[rel] = await ProbeProblem.of(e, full);
        }
      }

      Future<void> readAll(List<String> list) {
        var next = 0;
        Future<void> worker() async {
          // 期间换了目录（id 变了）就停下，不再为旧目录探测剩下的文件。
          while (next < list.length && id == _scanId) {
            await read(list[next++]);
          }
        }

        return Future.wait(List.generate(4, (_) => worker()));
      }

      await readAll(files);
      final again = [
        for (final rel in files)
          if (problems[rel]?.passing ?? false) rel,
      ];
      if (again.isNotEmpty && id == _scanId) {
        await Future<void>.delayed(retryDelay);
        problems = {
          for (final e in problems.entries)
            if (!e.value.passing) e.key: e.value,
        };
        await readAll(again);
      }
      if (id != _scanId) return null; // 期间又换了目录
      // 并发读取完成的先后不固定，按相对路径排好，保证每次结果一样。
      clips.sort((a, b) => naturalCompare(a.relativePath, b.relativePath));
      final unreadable = [
        for (final rel in files)
          if (problems.containsKey(rel)) rel,
      ];
      _unreadable = [for (final rel in unreadable) p.basename(rel)];
      if (clips.isEmpty) {
        // 没有可用素材：不显示成“已就绪”，清掉选择。
        _source = null;
        _clips = null;
        if (files.isEmpty) {
          return unreadableDirs.isEmpty ? '输入文件夹及一级子目录中未找到任何视频文件！' : '素材目录读取失败：${unreadableDirs.take(3).join('、')}';
        }
        return '${files.length} 个视频都读不出时长\n${_reasons(unreadable, problems)}';
      }
      _clips = clips;
      final warnings = [
        if (unreadable.isNotEmpty) '有 ${unreadable.length} 个视频读不出时长，已跳过\n${_reasons(unreadable, problems)}',
        if (unreadableDirs.isNotEmpty) '有 ${unreadableDirs.length} 个子目录读取失败，已跳过：${unreadableDirs.take(3).join('、')}',
      ];
      return warnings.isEmpty ? null : warnings.join('\n');
    } catch (e) {
      if (id == _scanId) {
        _source = null;
        _clips = null;
      }
      return '素材目录读取失败：$e';
    } finally {
      if (id == _scanId) {
        _scanning = false;
        _notify();
      }
    }
  }

  /// 读不出的素材按原因归到一起，一种原因一行：哪几个、为什么、怎么办。最多三种，多的写个数。
  static String _reasons(List<String> files, Map<String, ProbeProblem> problems) {
    final groups = <ProbeProblem, List<String>>{};
    // 不同子文件夹里有同名的：带上文件夹，分得清是哪一个（5.54.6）。
    final names = files.map(p.basename).toList();
    for (final rel in files) {
      final name = p.basename(rel);
      (groups[problems[rel]!] ??= []).add(names.where((n) => n == name).length > 1 ? rel : name);
    }
    final sorted = groups.entries.toList()..sort((a, b) => b.value.length.compareTo(a.value.length));
    final rest = sorted.skip(3).fold(0, (n, e) => n + e.value.length);
    return [
      for (final e in sorted.take(3))
        '${e.value.take(2).join('、')}${e.value.length > 2 ? ' 等 ${e.value.length} 个' : ''}：${e.key.advice}',
      if (rest > 0) '另外 $rest 个是别的原因',
    ].join('\n');
  }

  String? setExport(String path) {
    if (!FileSystemEntity.isDirectorySync(path)) return '请拖入有效的文件夹！';
    _export = path;
    _notify();
    return null;
  }

  /// 4.0 完成后清空两个拖放区和时长。
  void reset() {
    _scanId++;
    cancelAnalysis();
    _analysis.clear();
    _source = null;
    _export = null;
    _clips = null;
    _unreadable = const [];
    _scanning = false;
    targetText = '';
    _notify();
  }

  /// 一批完成后按 4.0 清空，但用户在处理期间已经换了素材目录、导出目录或时长（准备下一批）时保留新的选择。
  /// 返回是否清空了。
  bool resetAfter(MontageBatchResult r) {
    final s = r.selection;
    if (s != null && (s.source != _source || s.export != _export || s.target != targetText)) return false;
    // 这一批跑着的时候又点了开始（正在分析，或者已经排进了新的一批）：别把新的那批清掉。
    if (_starting || r.batchId != _batchId) return false;
    reset();
    return true;
  }

  /// 开始混剪。返回需要提示用户的错误；正常开始时返回 null。校验文案与 4.0 相同。
  Future<String?> start() async {
    final queue = engine.queue;
    if (engine.executor == null || queue == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (_starting) return null;
    _startedCount = 0;
    if (_source == null) return '请拖入素材目录！';
    if (targetText.trim().isEmpty) return '请填写单个合成时长！';
    final target = double.tryParse(targetText.trim());
    if (target == null || !target.isFinite) return '请输入有效的时长数值！';
    if (target <= 0) return '合成时长必须大于0！';
    if (target < kMontageMinTarget) return '单个合成时长至少 ${kMontageMinTarget.toStringAsFixed(0)} 秒！';
    if (_scanning) return '正在读取素材时长，请稍候';
    final clips = _clips;
    if (clips == null || clips.isEmpty) return '输入文件夹及一级子目录中未找到任何视频文件！';
    if (montageCount(totalSeconds ?? 0, target) == 0) return '视频总时长不足';
    final exportRoot = _export ?? _defaultExport();
    if (!Directory(exportRoot).existsSync()) return '导出目录不存在！';
    final selection = (source: _source, export: _export, target: targetText);
    final mode = this.mode, pace = this.pace, skipWaste = this.skipWaste, blurFill = fill == MontageFill.blur;

    _starting = true;
    _notify();
    try {
      final List<List<MontagePiece>> plan;
      var skipped = 0.0;
      if (mode == MontageMode.smart) {
        final scanId = _scanId;
        final analysis = await _analyze(clips);
        // 取消了，或者分析期间换了素材目录。
        if (analysis == null || _disposed || scanId != _scanId) return null;
        final sources = _sources(clips, skipWaste);
        if (skipWaste) {
          for (final c in clips) {
            for (final w in analysis[c.path]?.waste ?? const <Segment>[]) {
              skipped += max(0.0, min(w.end, c.duration) - max(w.start, 0.0));
            }
          }
        }
        plan = planSmartMontage(sources, target, pace: pace, random: _random);
        if (plan.isEmpty) {
          return skipped > 0
              ? '去掉黑场和定格画面后，剩下的画面不够合成一条。可以把单个视频时长改短，或在合成参数里关掉“跳过废片段”。'
              : '能用的画面不够合成一条。把单个视频时长改短一些，或在合成参数里把节奏调快再试。';
        }
      } else {
        plan = planMontage(clips, target, order: order, random: _random);
        if (plan.isEmpty) return '视频总时长不足';
      }
      // 同一秒内连开两批时自动加 _2，不会互相覆盖。
      final batchId = ++_batchId;
      final folder = await createUniqueFolder(p.join(exportRoot, montageFolderName(_now())));
      final encode = await engine.encodePlan();
      final encoder = encode.encoder;
      if (_disposed) return null;
      final (width, height) = montageResolution(clips);
      if (_disposed) return null;
      // 成片是普通画面：HDR 素材用到时先转换（这台机器转不了就照旧）。
      final hdrInputs = <String, HdrTransfer>{
        if (encode.toSdr)
          for (final c in clips)
            if (c.hdr != null) c.path: c.hdr!,
      };
      final jobs = <FfmpegJob>[];
      for (final (i, pieces) in plan.indexed) {
        final output = p.join(folder, montageFileName(i + 1));
        // 上限只看这一条真正用到的素材。
        final used = {for (final piece in pieces) piece.input};
        final rate = montageRate(
          clips.where((c) => used.contains(c.path)),
          width: width,
          height: height,
          hardwareQuality: encode.hardwareQuality,
        );
        List<String> args(H264Encoder e) => montageArgs(
          pieces: pieces,
          output: output,
          width: width,
          height: height,
          encoder: e,
          rate: rate,
          hdrInputs: hdrInputs,
          mute: mute,
          blurFill: blurFill,
        );
        jobs.add(
          FfmpegJob(
            title: montageFileName(i + 1),
            group: p.basename(folder),
            outputPath: output,
            duration: Duration(microseconds: (target * 1e6).round()),
            args: args(encoder),
            fallbackArgs: encoder.isHardware ? args(H264Encoder.x264) : null,
          ),
        );
      }
      late final StreamSubscription<List<JobState>> sub;
      _encodingIds.addAll(jobs.map((j) => j.id));
      sub = watchBatch(queue, jobs, (states) {
        _batchSubs.remove(sub);
        _encodingIds.removeAll(jobs.map((j) => j.id));
        _notify();
        unawaited(
          _finishBatch(
            states,
            folder,
            encoder,
            selection,
            mode: mode,
            skipped: skipped,
            sourceCount: plan.expand((x) => x).map((x) => x.input).toSet().length,
            batchId: batchId,
          ),
        );
      });
      _batchSubs.add(sub);
      queue.addAll(jobs);
      _startedCount = jobs.length;
      _notify();
      return null;
    } catch (e) {
      return '启动任务时发生错误：$e';
    } finally {
      _starting = false;
      _notify();
    }
  }

  /// 分析每个素材的镜头切换、黑场和静止画面（一遍解码都算出来）。返回 null 表示被取消。
  ///
  /// 执行器不能逐帧输出画面，或某个素材分析失败时，那个素材当成“一个镜头、没有废片段”。
  Future<Map<String, _Analysis>?> _analyze(List<MontageClip> clips) async {
    final executor = engine.executor;
    final todo = [
      for (final c in clips)
        if (!_analysis.containsKey(c.path)) c,
    ];
    if (executor == null || executor is! FrameStreamer || todo.isEmpty) return _analysis;
    final streamer = executor as FrameStreamer;
    final token = _analysisToken = CancelToken();
    final scanId = _scanId;
    final total = todo.fold<double>(0, (s, c) => s + c.duration);
    final done = <String, double>{};
    void report() {
      _progress = total <= 0 ? null : (done.values.fold<double>(0, (a, b) => a + b) / total).clamp(0.0, 1.0);
      _notify();
    }

    _status = '正在分析镜头（${todo.length} 个素材）';
    _progress = 0;
    _notify();
    try {
      var next = 0;
      Future<void> worker() async {
        while (next < todo.length && !token.isCancelled) {
          final clip = todo[next++];
          try {
            final probe = await executor.probe(clip.path);
            final (w, h) = shotFrameSize(probe.width ?? 0, probe.height ?? 0);
            final fps = shotDetectFps(probe.frameRate);
            final shots = ShotDetector(width: w, height: h, fps: fps);
            final waste = WasteDetector(width: w, height: h, fps: fps);
            var lastReport = 0;
            final result = await streamer.streamFrames(
              shotFrameArgs(clip.path, width: w, height: h, fps: fps),
              frameBytes: w * h * 3,
              cancel: token,
              onFrame: (frame) {
                shots.addFrame(frame);
                waste.addFrame(frame);
                if (shots.frameCount - lastReport >= 60) {
                  lastReport = shots.frameCount;
                  done[clip.path] = min(clip.duration, shots.frameCount / fps);
                  report();
                }
              },
            );
            // 取消了、或者期间换了素材目录（缓存已清空）：不写结果。
            if (token.isCancelled || scanId != _scanId) return;
            // 只记成功的；失败的这次当成“一个镜头、没有废片段”，下次开始会重新分析。
            if (result.ok) _analysis[clip.path] = (cuts: shots.finish(), waste: waste.finish());
          } catch (_) {
            if (token.isCancelled || scanId != _scanId) return;
          }
          done[clip.path] = clip.duration;
          report();
        }
      }

      await Future.wait(List.generate(2, (_) => worker()));
      return token.isCancelled ? null : _analysis;
    } finally {
      if (identical(_analysisToken, token)) _analysisToken = null;
      _status = null;
      _progress = null;
      _notify();
    }
  }

  Future<void> _finishBatch(
    List<JobState> states,
    String folder,
    H264Encoder encoder,
    ({String? source, String? export, String target}) selection, {
    required MontageMode mode,
    required double skipped,
    required int sourceCount,
    required int batchId,
  }) async {
    final ok = states.where((s) => s.status == JobStatus.succeeded).toList();
    if (ok.isEmpty) await removeIfEmpty(folder);
    if (_disposed) return;
    onBatchFinished?.call(
      MontageBatchResult(
        outputFolder: folder,
        outputs: [for (final s in ok) s.outputPath],
        failed: states.where((s) => s.status == JobStatus.failed).length,
        cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
        encoder: encoder,
        cpuFallback: ok.where((s) => s.usedFallback).length,
        selection: selection,
        mode: mode,
        skippedSeconds: skipped,
        sourceCount: sourceCount,
        batchId: batchId,
        errors: batchErrors(states),
      ),
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _scanId++;
    cancelAnalysis();
    for (final sub in _batchSubs) {
      sub.cancel();
    }
    super.dispose();
  }
}

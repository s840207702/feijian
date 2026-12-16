import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 一批任务全部结束后的结果。
class MiyinBatchResult {
  const MiyinBatchResult({
    required this.outputFolder,
    required this.outputs,
    required this.failed,
    required this.cancelled,
    this.single = false,
    this.errors = const [],
  });

  /// 失败的文件和原因（完成提示里直接写出来）。
  final List<BatchError> errors;

  /// 输出位置：单个文件是桌面，多个是本批的导出文件夹。
  final String outputFolder;

  /// 成功生成的文件。
  final List<String> outputs;
  final int failed;
  final int cancelled;

  /// 本批只有一个文件（直接导出到桌面）。
  final bool single;
}

/// 让用户为格式转换选一个目标格式；返回 null 表示取消。
/// [currentExtension] 是这批文件共同的扩展名（例如 `.wav`），格式不止一种时为 null。
typedef FormatChooser = Future<AudioFormat?> Function(String? currentExtension);

/// 觅音页面的状态和流程：拖入 → 筛选 → （转换模式下选格式）→ 探测 → 规划输出 → 入队 → 整批结束回调。
///
/// 只做编排，命令和文件名规则都在 feijian_core 里。
class MiyinController extends ChangeNotifier {
  /// 本页排进队列、还没做完的任务（停止只停这些）。
  // 排进队列就刷新页面，停止按钮马上出来。
  late final _running = PageJobs(() {
    if (!_disposed) notifyListeners();
  });

  /// 有文件正在队列里出。
  bool get encoding => _running.active;

  /// 停止本页正在出的：没做完的取消，做好的留着（审查 R12）。
  void stopEncoding() => _running.stop(engine.queue);

  MiyinController(this.engine, {String Function()? outputBase, DateTime Function()? now})
    : _outputBase = outputBase ?? DesktopPaths.desktop,
      _now = now ?? DateTime.now;

  final EngineService engine;
  final String Function() _outputBase;
  final DateTime Function() _now;

  MiyinMode _mode = MiyinMode.extractAudio;
  AudioFormat _format = AudioFormat.mp3;
  bool _preparing = false;
  bool _disposed = false;

  /// 一次拖入从开始到入队（含选格式）期间为 true，防止重复拖入。
  bool _handling = false;
  String? _lastOutputFolder;
  final Set<String> _jobIds = {};
  final List<StreamSubscription<List<JobState>>> _batchSubs = [];

  /// 整批任务结束时调用，页面用它提示并打开输出位置（4.0 完成后会自动打开文件夹）。
  void Function(MiyinBatchResult result)? onBatchFinished;

  MiyinMode get mode => _mode;

  /// 最近一次选择的转换格式。
  AudioFormat get format => _format;

  /// 正在展开文件夹、探测文件。
  bool get preparing => _preparing;

  /// 最近一批任务的输出目录。
  String? get lastOutputFolder => _lastOutputFolder;

  List<JobState> get jobs => engine.queue?.jobs.where((s) => _jobIds.contains(s.job.id)).toList() ?? const [];

  /// 读取文件期间不能切换模式（海报此时也不响应双击）：本批按拖入时的模式处理。
  set mode(MiyinMode value) {
    if (_handling || _mode == value) return;
    _mode = value;
    _notify();
  }

  /// 4.0：双击海报在“提取音频”和“格式转换”之间切换。
  void toggleMode() => mode = _mode == MiyinMode.extractAudio ? MiyinMode.convertAudio : MiyinMode.extractAudio;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 处理拖入或选中的路径，返回需要提示用户的消息。
  /// 格式转换模式下会调用 [chooseFormat] 让用户选格式；不传则沿用上次的格式。
  /// [extractAs] 是提取音频存成的格式（5.33.0，面板第二步选的）；不给时存 WAV。
  Future<List<String>> handlePaths(List<String> paths, {FormatChooser? chooseFormat, AudioFormat? extractAs}) async {
    final executor = engine.executor;
    final queue = engine.queue;
    if (executor == null || queue == null || paths.isEmpty || _handling || _disposed) return const [];
    _handling = true;

    _setPreparing(true);
    try {
      return await _prepare(paths, executor, queue, chooseFormat, extractAs);
    } finally {
      _handling = false;
      _setPreparing(false);
    }
  }

  void _setPreparing(bool value) {
    if (_preparing == value) return;
    _preparing = value;
    _notify();
  }

  Future<List<String>> _prepare(
    List<String> paths,
    MediaExecutor executor,
    JobQueue queue,
    FormatChooser? chooseFormat,
    AudioFormat? extractAs,
  ) async {
    // 整批按开始时的模式和格式处理，中途的改动不影响这一批。
    final mode = _mode;
    var format = _format;
    final extract = mode == MiyinMode.extractAudio;

    final messages = <String>[];
    final skippedDirs = <String>[];
    final files = await collectFiles(paths, skipped: skippedDirs);
    if (_disposed) return const [];
    if (skippedDirs.isNotEmpty) messages.add(_skippedMessage('无法读取的文件夹', skippedDirs));
    if (files.isEmpty) return [...messages, '未找到可处理的文件'];

    final candidates = files.where(extract ? isVideoFile : isAudioFile).toList();
    if (candidates.isEmpty) return [...messages, extract ? '未找到支持的视频文件' : '未找到支持的音频文件'];
    if (candidates.length != files.length) {
      messages.add('共 ${files.length} 个文件，其中 ${candidates.length} 个可处理，其余已忽略');
    }

    // 与 4.0 一样：找到音频文件后弹出一次格式选择，整批使用同一个格式。
    // 选格式期间收起“正在读取”的遮罩，避免弹窗背后还在转圈。
    // 4.0 只看第一个文件的格式并隐藏它；一批里有多种格式时改为全部可选（否则没法把整批统一成第一个文件的格式）。
    if (!extract && chooseFormat != null) {
      _setPreparing(false);
      final extensions = candidates.map(lowerExtension).toSet();
      final chosen = await chooseFormat(extensions.length == 1 ? extensions.single : null);
      if (chosen == null || _disposed) return const [];
      format = _format = chosen;
      _setPreparing(true);
    }

    final probes = await _probeAll(executor, candidates);
    if (_disposed) return const [];
    final usable = <String>[];
    final silent = <String>[];
    final unreadable = <String>[];
    for (final file in candidates) {
      final probe = probes[file];
      if (probe == null) {
        unreadable.add(p.basename(file));
      } else if (probe.hasAudio) {
        usable.add(file);
      } else {
        silent.add(p.basename(file));
      }
    }
    if (silent.isNotEmpty) messages.add(_skippedMessage('没有音轨', silent));
    if (unreadable.isNotEmpty) messages.add(_skippedMessage('无法读取（文件可能已损坏）', unreadable));
    if (usable.isEmpty) {
      return [...messages, extract ? '没有可提取音频的视频' : '没有可转换的音频文件'];
    }

    // 与 4.0 相同：单个文件直接导出到桌面，多个文件导出到桌面上带时间戳的文件夹（保留子目录结构）。
    // 只有一个可用文件时不保留子目录，免得在桌面上建出文件夹。
    // 同一秒内连开两批时文件夹加 _2，两批不会写进同一个文件夹。
    final desktop = _outputBase();
    final single = usable.length == 1;
    final outputRoot = single
        ? desktop
        : await createUniqueFolder(p.join(desktop, timestampedFolderName(miyinBatchFolderPrefix, _now())));
    if (_disposed) return const [];
    final baseDir = single
        ? p.dirname(usable.single)
        : commonBaseDir(paths, isDirectory: FileSystemEntity.isDirectorySync);
    final planner = OutputPlanner(outputRoot: outputRoot, exists: outputTaken(queue));
    final extension = miyinOutputExtension(mode, extract ? extractAs : format);

    final jobs = [
      for (final input in usable)
        () {
          final output = planner.plan(
            input: input,
            baseDir: baseDir,
            baseName: miyinOutputBaseName(input: input, mode: mode, format: format),
            extension: extension,
          );
          return FfmpegJob(
            title: p.basename(input),
            outputPath: output,
            duration: probes[input]?.duration,
            args: extract
                ? extractAudioArgs(
                    input: input,
                    output: output,
                    format: extractAs,
                    sourceBits: probes[input]?.audioBits,
                  )
                : convertAudioArgs(input: input, output: output, format: format, sourceBits: probes[input]?.audioBits),
          );
        }(),
    ];
    _jobIds.addAll(jobs.map((j) => j.id));
    _lastOutputFolder = outputRoot;
    _running.add(jobs);
    _batchSubs.add(
      watchBatch(queue, jobs, (states) {
        _running.finish(jobs);
        if (!_disposed) notifyListeners();
        if (!single) unawaited(_cleanupIfEmpty(outputRoot, states));
        if (_disposed) return;
        onBatchFinished?.call(
          MiyinBatchResult(
            outputFolder: outputRoot,
            single: single,
            outputs: [
              for (final s in states)
                if (s.status == JobStatus.succeeded) s.outputPath,
            ],
            failed: states.where((s) => s.status == JobStatus.failed).length,
            cancelled: states.where((s) => s.status == JobStatus.cancelled).length,
            errors: batchErrors(states),
          ),
        );
      }),
    );
    queue.addAll(jobs);
    return messages;
  }

  Future<void> _cleanupIfEmpty(String folder, List<JobState> states) async {
    if (states.any((s) => s.status == JobStatus.succeeded)) return;
    // 子目录也可能是空的（保留目录结构时由任务建出来）。
    final dir = Directory(folder);
    try {
      if (!await dir.exists()) return;
      final subdirs = await dir.list(recursive: true).where((e) => e is Directory).map((e) => e.path).toList();
      subdirs.sort((a, b) => b.length.compareTo(a.length));
      for (final sub in subdirs) {
        await removeIfEmpty(sub);
      }
    } on FileSystemException {
      // 留给用户处理。
    }
    await removeIfEmpty(folder);
  }

  static String _skippedMessage(String reason, List<String> names) {
    final shown = names.take(5).join('、');
    final more = names.length > 5 ? ' 等 ${names.length} 个' : '';
    return '$reason，已跳过：$shown$more';
  }

  /// 并发探测，最多同时 4 个 ffprobe。探测失败的文件结果为 null。
  Future<Map<String, ProbeResult?>> _probeAll(MediaExecutor executor, List<String> files) async {
    final results = <String, ProbeResult?>{};
    var next = 0;
    Future<void> worker() async {
      while (next < files.length && !_disposed) {
        final file = files[next++];
        try {
          results[file] = await executor.probe(file);
        } catch (_) {
          results[file] = null;
        }
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    return results;
  }

  @override
  void dispose() {
    _disposed = true;
    for (final sub in _batchSubs) {
      sub.cancel();
    }
    super.dispose();
  }
}

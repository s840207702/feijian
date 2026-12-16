import 'dart:async';
import 'dart:io';

import 'file_ops.dart';
import 'media_executor.dart';

/// 任务开始前才定下来的参数，见 [FfmpegJob.prepare]。
typedef JobArgs = ({List<String> args, List<String>? fallbackArgs});

/// 一个待执行的 FFmpeg 任务。
class FfmpegJob {
  FfmpegJob({
    required this.title,
    required this.args,
    required this.outputPath,
    this.duration,
    this.fallbackArgs,
    this.group,
    this.prepare,
  }) : id = '${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

  static int _seq = 0;

  final String id;

  /// 列表上显示的名字，一般是输入文件名。
  final String title;
  final List<String> args;

  /// 想放到哪。[args] 里也写这个路径：轮到它时队列换成旁边的临时文件，做好了才交到这里；
  /// 那时名字已经被别的文件占了就加序号，真正的位置看 [JobState.outputPath]（复审 B05）。
  final String outputPath;

  /// 输入时长，用来算进度百分比；未知时进度条显示为不定状态。
  final Duration? duration;

  /// 第一次失败（非取消）后改用这组参数重试一次，例如硬件编码失败时退回 CPU 编码（4.0 的做法）。
  final List<String>? fallbackArgs;

  /// 任务分组名，例如同一个视频切出来的多个片段；任务列表按它显示。
  final String? group;

  /// 轮到这个任务时先做的准备，返回这次实际用的参数（代替 [args]、[fallbackArgs]）。
  /// 用来放“开始前要花几秒”的事，例如试编几小段估码率：排队时不用等，占的是这个任务自己的并发名额，取消时一起停。
  /// 准备失败（抛异常）就用原来的 [args]。
  final Future<JobArgs> Function(CancelToken cancel)? prepare;
}

enum JobStatus { queued, running, succeeded, failed, cancelled }

class JobState {
  const JobState(
    this.job,
    this.status, {
    this.progress,
    this.error,
    this.usedFallback = false,
    this.savedAs,
    this.stopping = false,
  });

  final FfmpegJob job;
  final JobStatus status;
  final double? progress;
  final String? error;

  /// 做好后真正放到的位置；没做好时为 null。
  final String? savedAs;

  /// 成品在哪（没做好时是打算放的位置）。
  String get outputPath => savedAs ?? job.outputPath;

  /// 第一次失败后改用了 [FfmpegJob.fallbackArgs]（例如硬件编码失败退回 CPU、快切失败改为重新编码）。
  final bool usedFallback;

  /// 正在做的任务已经叫停，等它退出。
  final bool stopping;

  bool get isFinished => status == JobStatus.succeeded || status == JobStatus.failed || status == JobStatus.cancelled;

  JobState copyWith({
    JobStatus? status,
    double? progress,
    String? error,
    bool? usedFallback,
    String? savedAs,
    bool? stopping,
  }) => JobState(
    job,
    status ?? this.status,
    progress: progress ?? this.progress,
    error: error ?? this.error,
    usedFallback: usedFallback ?? this.usedFallback,
    savedAs: savedAs ?? this.savedAs,
    stopping: stopping ?? this.stopping,
  );
}

/// 任务队列：限制并发数，统一处理进度、取消、失败清理。
///
/// 取代旧版每个功能页各自管理的 QThread / QProcess。
class JobQueue {
  JobQueue(this.executor, {this.concurrency = 2});

  final MediaExecutor executor;
  final int concurrency;

  final List<String> _order = [];
  final Map<String, JobState> _states = {};
  final Map<String, CancelToken> _tokens = {};
  final StreamController<List<JobState>> _changes = StreamController.broadcast();
  int _running = 0;

  /// 每次有任务状态变化都会推送完整列表。
  Stream<List<JobState>> get changes => _changes.stream;

  List<JobState> get jobs => [for (final id in _order) _states[id]!];

  bool get isBusy => _states.values.any((s) => !s.isFinished);

  /// 新的一批进来时，如果前面的都做完了，先把做完的记录清掉：每一批的最终状态都已经推送过
  /// （各页在 [changes] 里记下了），留着只会让每次推送越来越慢（审查 R16：连跑 20 批 × 100 个，
  /// 不清时每批多花的时间从 18 毫秒涨到 208 毫秒）。还有没做完的就先不清，免得正在看的那批进度跳。
  void addAll(Iterable<FfmpegJob> jobs) {
    if (!isBusy) _dropFinished();
    for (final job in jobs) {
      _order.add(job.id);
      _states[job.id] = JobState(job, JobStatus.queued);
      _tokens[job.id] = CancelToken();
    }
    _emit();
    _pump();
  }

  void cancel(String id) => cancelMany([id]);

  /// 取消全部。
  void cancelAll() => cancelMany(_order);

  /// 取消这几个，别的照做。排队中的一起改状态，最后只推送一次：每次推送都带着完整列表，
  /// 上千个片段逐个推送会卡住界面（复审 B07）。
  void cancelMany(Iterable<String> ids) {
    var changed = false;
    for (final id in List.of(ids)) {
      changed = _cancelQuietly(id) || changed;
    }
    if (changed) _emit();
  }

  /// 取消一个任务但不推送；返回状态是否改变：排队中的直接变为已取消，正在做的记上“正在停”。
  bool _cancelQuietly(String id) {
    final state = _states[id];
    if (state == null || state.isFinished || state.stopping) return false;
    _tokens[id]!.cancel();
    _states[id] = state.status == JobStatus.queued
        ? state.copyWith(status: JobStatus.cancelled)
        : state.copyWith(stopping: true);
    return true;
  }

  /// 移除已结束的任务。
  void clearFinished() {
    _dropFinished();
    _emit();
  }

  void _dropFinished() {
    _order.removeWhere((id) {
      final done = _states[id]!.isFinished;
      if (done) {
        _states.remove(id);
        _tokens.remove(id);
      }
      return done;
    });
  }

  Future<void> dispose() async {
    cancelAll();
    await _changes.close();
  }

  void _pump() {
    while (_running < concurrency) {
      final nextId = _order.where((id) => _states[id]!.status == JobStatus.queued).firstOrNull;
      if (nextId == null) return;
      _running++;
      unawaited(
        _runJob(nextId).whenComplete(() {
          _running--;
          _pump();
        }),
      );
    }
  }

  Future<void> _runJob(String id) async {
    final job = _states[id]!.job;
    final token = _tokens[id]!;
    _update(id, status: JobStatus.running, progress: 0);

    // 先写自己的临时文件，做好才交到正式的名字：排队期间、导出期间出现的同名文件不会被盖掉，
    // 失败、取消、换编码重来也只删自己写的那个（复审 B05）。
    final temp = writingPath(job.outputPath);
    List<String> toTemp(List<String> args) => [for (final a in args) a == job.outputPath ? temp : a];
    try {
      var args = job.args;
      var fallback = job.fallbackArgs;
      final prepare = job.prepare;
      if (prepare != null) {
        try {
          final prepared = await prepare(token);
          args = prepared.args;
          fallback = prepared.fallbackArgs;
        } catch (_) {
          // 准备不成不影响任务本身。
        }
        if (token.isCancelled) {
          _update(id, status: JobStatus.cancelled);
          return;
        }
      }
      await File(job.outputPath).parent.create(recursive: true);
      var result = await executor.run(
        toTemp(args),
        totalDuration: job.duration,
        onProgress: (value) => _update(id, progress: value),
        cancel: token,
      );
      if (!result.ok && !result.cancelled && fallback != null) {
        await deleteQuietly(temp);
        _update(id, progress: 0, usedFallback: true);
        result = await executor.run(
          toTemp(fallback),
          totalDuration: job.duration,
          onProgress: (value) => _update(id, progress: value),
          cancel: token,
        );
      }
      if (result.ok) {
        _update(id, status: JobStatus.succeeded, progress: 1, savedAs: await commitFile(temp, job.outputPath));
      } else {
        await deleteQuietly(temp);
        _update(
          id,
          status: result.cancelled ? JobStatus.cancelled : JobStatus.failed,
          error: result.cancelled ? null : _lastMeaningfulLine(result.log, result.exitCode),
        );
      }
    } on FileSystemException catch (e) {
      // 做好了但改不了名的（见 [commitFile]）留着，别的清掉。
      if (e.path != temp) await deleteQuietly(temp);
      _update(id, status: JobStatus.failed, error: e.osError == null ? e.message : '存不进去：${fileProblem(e)}');
    } catch (e) {
      await deleteQuietly(temp);
      _update(id, status: JobStatus.failed, error: '$e');
    }
  }

  String _lastMeaningfulLine(String log, int exitCode) {
    final lines = log.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    return lines.isEmpty ? 'ffmpeg 退出码 $exitCode' : lines.last;
  }

  void _update(String id, {JobStatus? status, double? progress, String? error, bool? usedFallback, String? savedAs}) {
    final current = _states[id];
    if (current == null) return;
    // 已结束的任务不再接收迟到的进度。
    if (current.isFinished) return;
    _states[id] = current.copyWith(
      status: status,
      progress: progress,
      error: error,
      usedFallback: usedFallback,
      savedAs: savedAs,
    );
    _emit();
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(jobs);
  }
}

import 'dart:async';
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 不调 ffmpeg、几步就做完的执行器。
class _Instant implements MediaExecutor {
  @override
  String get description => 'fake';
  @override
  Future<String?> version() async => 'fake';
  @override
  Future<ProbeResult> probe(String path) async => const ProbeResult(duration: null, hasAudio: false, hasVideo: false);
  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    await Future<void>.delayed(Duration.zero);
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

/// 写一点东西到输出（最后一个参数）：带 bad 的失败，带 hang 的写一半等停止。
class _Writer extends _Instant {
  final runs = <List<String>>[];

  /// 每次写完、返回之前调。
  void Function()? during;

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    runs.add(args);
    File(args.last).writeAsStringSync('成品 ${args.first}');
    during?.call();
    if (args.contains('hang')) {
      while (!cancel!.isCancelled) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      return const RunResult(exitCode: -1, cancelled: true, log: '');
    }
    return RunResult(exitCode: args.contains('bad') ? 1 : 0, cancelled: false, log: '编码器坏了');
  }
}

void main() {
  test('停一组：只推送几次，别的照做（复审 B07）', () async {
    final gate = Completer<JobArgs>();
    final tmp = Directory.systemTemp.createTempSync('job_queue_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    FfmpegJob job(String name) => FfmpegJob(
      title: name,
      args: [p.join(tmp.path, name)],
      outputPath: p.join(tmp.path, name),
      prepare: name == 'mine0' ? (_) => gate.future : null,
    );
    final mine = [for (var i = 0; i < 1000; i++) job('mine$i')], other = [job('other0'), job('other1')];
    final q = JobQueue(_Writer(), concurrency: 1);
    addTearDown(q.dispose);
    q.addAll([...mine, ...other]);
    await Future<void>.delayed(Duration.zero);
    var events = 0;
    final seen = <bool>[];
    final sub = q.changes.listen((s) {
      events++;
      seen.add(s.first.stopping);
    });
    q.cancelMany(mine.map((j) => j.id));
    await Future<void>.delayed(Duration.zero);
    expect(events, 1);
    expect(seen.single, isTrue, reason: '正在做的那个记上“正在停”');
    q.cancelMany(mine.map((j) => j.id)); // 再点一次不再推送
    await Future<void>.delayed(Duration.zero);
    expect(events, 1);
    gate.complete((args: const <String>[], fallbackArgs: null));
    await q.changes.firstWhere((s) => s.every((j) => j.isFinished));
    await sub.cancel();
    expect(events, lessThan(10));
    expect(q.jobs.take(1000).map((s) => s.status).toSet(), {JobStatus.cancelled});
    expect(q.jobs.skip(1000).map((s) => s.status), [JobStatus.succeeded, JobStatus.succeeded]);
  });

  group('不碰别人的文件（2026-12-15 复审 B05）', () {
    late Directory tmp;
    late String out;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('job_queue_');
      out = p.join(tmp.path, '片子.mp4');
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    Map<String, String> files() => {
      for (final f in tmp.listSync().whereType<File>()) p.basename(f.path): f.readAsStringSync(),
    };

    Future<JobState> run(List<String> args, {List<String>? fallback, bool stop = false, int queues = 1}) async {
      final exec = _Writer();
      // 写的时候，别人在同一个位置放了同名文件。
      exec.during = () => File(out).writeAsStringSync('KEEP');
      final q = JobQueue(exec);
      addTearDown(q.dispose);
      final job = FfmpegJob(title: '片子', args: args, fallbackArgs: fallback, outputPath: out);
      final done = q.changes.firstWhere((s) => s.single.isFinished);
      q.addAll([job]);
      if (stop) {
        while (exec.runs.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        q.cancel(job.id);
      }
      final s = (await done).single;
      expect(exec.runs.map((a) => a.last), everyElement(isNot(out)), reason: '先写临时文件');
      return s;
    }

    test('成功：同名的不动，成品换个名字，状态里是真正的位置', () async {
      final s = await run(['1', out]);
      expect((s.status, p.basename(s.outputPath)), (JobStatus.succeeded, '片子_2.mp4'));
      expect(files(), {'片子.mp4': 'KEEP', '片子_2.mp4': '成品 1'});
    });

    test('失败、换编码重来也失败、停止：只清自己写的', () async {
      expect((await run(['1', 'bad', out])).error, '编码器坏了');
      expect(files(), {'片子.mp4': 'KEEP'});
      expect((await run(['1', 'bad', out], fallback: ['2', 'bad', out])).status, JobStatus.failed);
      expect(files(), {'片子.mp4': 'KEEP'});
      expect((await run(['1', 'hang', out], stop: true)).status, JobStatus.cancelled);
      expect(files(), {'片子.mp4': 'KEEP'});
    });

    test('第一种编码失败、第二种成功：成品是第二种的', () async {
      final s = await run(['1', 'bad', out], fallback: ['2', out]);
      expect((s.status, s.usedFallback), (JobStatus.succeeded, true));
      expect(files(), {'片子.mp4': 'KEEP', '片子_2.mp4': '成品 2'});
    });

    test('两个非剪同时往一个位置出：两份都在', () async {
      final qs = [for (var i = 0; i < 2; i++) JobQueue(_Writer())];
      final jobs = [
        for (var i = 0; i < 2; i++) FfmpegJob(title: '$i', args: ['$i', out], outputPath: out),
      ];
      final done = [for (final q in qs) q.changes.firstWhere((s) => s.single.isFinished)];
      for (final (i, q) in qs.indexed) {
        addTearDown(q.dispose);
        q.addAll([jobs[i]]);
      }
      final states = [for (final s in await Future.wait(done)) s.single];
      expect(states.map((s) => File(s.outputPath).readAsStringSync()), ['成品 0', '成品 1']);
      expect(files(), hasLength(2));
    });
  });

  List<FfmpegJob> batch(String name, int n) => [
    for (var i = 0; i < n; i++) FfmpegJob(title: '$name$i', args: const [], outputPath: '/tmp/$name$i'),
  ];

  Future<void> runBatch(JobQueue q, List<FfmpegJob> jobs) async {
    final done = q.changes.firstWhere((s) => jobs.every((j) => s.any((x) => x.job.id == j.id && x.isFinished)));
    q.addAll(jobs);
    await done;
  }

  test('连跑很多批：前面都做完了才清旧记录，队列不会越攒越长（审查 R16）', () async {
    final q = JobQueue(_Instant());
    addTearDown(q.dispose);
    for (var b = 0; b < 20; b++) {
      await runBatch(q, batch('b$b-', 50));
    }
    expect(q.jobs.length, 50);
  });

  test('上一批还没做完时又来一批：不清，正在做的那批进度不丢', () async {
    final q = JobQueue(_Instant(), concurrency: 1);
    addTearDown(q.dispose);
    await runBatch(q, batch('a', 3));
    final b = batch('b', 3), c = batch('c', 3);
    final both = q.changes.firstWhere((s) => s.every((j) => j.isFinished) && s.length == 6);
    q.addAll(b); // 前面 a 都做完了：清掉 a
    q.addAll(c); // b 还在做：不清
    final s = await both;
    expect(s.map((j) => j.job.title), [...b, ...c].map((j) => j.title));
  });
}

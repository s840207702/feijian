import 'dart:io';

import 'package:feijian/src/services/batch_watch.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 完成提示里直接写失败的文件和原因（审查 R11：进度条不能点了，不能再叫人“点击顶部进度条查看原因”）。
void main() {
  FfmpegJob job(String title) => FfmpegJob(title: title, args: const [], outputPath: '/tmp/$title');

  test('挑出失败的，带上原因；没写原因的叫“处理失败”', () {
    final errors = batchErrors([
      JobState(job('a.mp4'), JobStatus.succeeded),
      JobState(job('b.mp4'), JobStatus.failed, error: 'Invalid data found when processing input'),
      JobState(job('c.mp4'), JobStatus.cancelled),
      JobState(job('d.mp4'), JobStatus.failed),
    ]);
    expect(errors, [
      (name: 'b.mp4', reason: 'Invalid data found when processing input'),
      (name: 'd.mp4', reason: '处理失败'),
    ]);
  });

  test('最多列两个，原因只取第一行、太长截断，多的写“另外 N 个”', () {
    final text = batchErrorLines([
      (name: 'a.mp4', reason: '\n第一行原因\n第二行'),
      (name: 'b.mp4', reason: '很' * 80),
      (name: 'c.mp4', reason: 'x'),
      (name: 'd.mp4', reason: 'y'),
    ]);
    expect(text.split('\n'), ['a.mp4：第一行原因', 'b.mp4：${'很' * 60}…', '另外 2 个也没成']);
    expect(text, isNot(contains('进度条')));
  });

  test('记下任务时通知页面（停止按钮马上出来），做完了就不算在做', () {
    var told = 0;
    final jobs = PageJobs(() => told++);
    final j = [FfmpegJob(title: 'a', args: const [], outputPath: '/tmp/a')];
    jobs.add(j);
    expect((told, jobs.active), (1, true));
    jobs.finish(j);
    expect(jobs.active, isFalse);
  });

  test('停止只停本页的：A 页停了，B 页的照样在做（审查 R12）', () async {
    final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
    if (await executor.version() == null) return markTestSkipped('找不到 ffmpeg');
    final tmp = await Directory.systemTemp.createTemp('page_jobs_test');
    addTearDown(() => tmp.delete(recursive: true));
    final queue = JobQueue(executor, concurrency: 2);
    FfmpegJob slow(String name) => FfmpegJob(
      title: name,
      args: ['-y', '-v', 'error', '-re', '-f', 'lavfi', '-i', 'testsrc2=d=30', '-f', 'null', '-'],
      outputPath: '${tmp.path}/$name',
    );
    final a = PageJobs(), b = PageJobs();
    final ja = [slow('a1')], jb = [slow('b1')];
    a.add(ja);
    b.add(jb);
    final started = queue.changes.firstWhere((s) => s.where((j) => j.status == JobStatus.running).length == 2);
    queue.addAll([...ja, ...jb]);
    await started;
    a.stop(queue);
    final after = await queue.changes.firstWhere((s) => s.any((j) => j.job.id == ja.single.id && j.isFinished));
    expect(after.firstWhere((j) => j.job.id == ja.single.id).status, JobStatus.cancelled);
    expect(after.firstWhere((j) => j.job.id == jb.single.id).status, JobStatus.running);
    b.stop(queue);
    await queue.changes.firstWhere((s) => s.every((j) => j.isFinished));
  });
}

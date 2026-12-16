import 'dart:async';
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';

/// 等一批任务全部结束后回调一次，带上每个任务的最终状态（顺序与 [jobs] 相同）。
///
/// 每个任务的最终状态在这里自己记下：用户在任务列表里“清除已完成”后，队列里就没有这些任务了，
/// 不能再从队列统计（否则数目不对，甚至永远等不到“全部结束”）。只回调一次。
/// 返回的订阅由调用方在释放时取消。
StreamSubscription<List<JobState>> watchBatch(
  JobQueue queue,
  List<FfmpegJob> jobs,
  void Function(List<JobState> states) onDone,
) {
  final finished = <String, JobState>{};
  var done = false;
  late final StreamSubscription<List<JobState>> sub;
  sub = queue.changes.listen((states) {
    if (done) return;
    final live = {for (final s in states) s.job.id: s};
    for (final job in jobs) {
      final s = live[job.id];
      if (s != null && s.isFinished) finished[job.id] = s;
      // 不在队列里了：只可能是结束后被清除。没记到状态（极少见）时按失败算，保证这一批能收尾。
      if (s == null && !finished.containsKey(job.id)) {
        finished[job.id] = JobState(job, JobStatus.failed, error: '已从任务列表移除');
      }
    }
    if (finished.length < jobs.length) return;
    done = true;
    unawaited(sub.cancel());
    onDone([for (final j in jobs) finished[j.id]!]);
  });
  return sub;
}

/// 新建导出文件夹 [base]；已存在时（例如同一秒内连开两批）依次改用 `_2`、`_3`……，两批不会写进同一个文件夹。
Future<String> createUniqueFolder(String base) async {
  var candidate = base;
  for (var n = 2; Directory(candidate).existsSync() || File(candidate).existsSync(); n++) {
    candidate = '${base}_$n';
  }
  await Directory(candidate).create(recursive: true);
  return candidate;
}

/// 文件夹为空时删除（一批没有任何成品时不留空文件夹）。
Future<void> removeIfEmpty(String folder) async {
  final dir = Directory(folder);
  try {
    if (await dir.exists() && await dir.list().isEmpty) await dir.delete();
  } on FileSystemException {
    // 留给用户处理。
  }
}

/// 规划输出文件名时判断路径是否已被占用：磁盘上已有同名文件或文件夹，或者队列里还没结束的任务要写这个路径。
///
/// 只看磁盘不够：前一批还在排队、文件没写出来时，后一批会规划出同一个路径，两边带 `-y` 互相覆盖，
/// 失败清理时还会删掉对方的成品。
bool Function(String path) outputTaken(JobQueue? queue) {
  final pending = {
    for (final s in queue?.jobs ?? const <JobState>[])
      if (!s.isFinished) _pathKey(s.outputPath),
  };
  return (path) =>
      pending.contains(_pathKey(path)) ||
      FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound;
}

// macOS 和 Windows 的默认文件系统都不区分大小写。
String _pathKey(String path) => path.toLowerCase();

/// 一批里失败的一个：哪个文件（任务的标题）、为什么。
typedef BatchError = ({String name, String reason});

/// 从一批任务的最终状态里挑出失败的，带上原因（5.45.0 去掉了任务抽屉，原因直接写在完成提示里）。
List<BatchError> batchErrors(List<JobState> states) => [
  for (final s in states)
    if (s.status == JobStatus.failed) (name: s.job.title, reason: s.error ?? '处理失败'),
];

/// 原因里第一句有字的话，太长截断。
String shortReason(String reason) {
  final line = reason.trim().split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '处理失败').trim();
  return line.length > 60 ? '${line.substring(0, 60)}…' : line;
}

/// 名字太长时省掉中间，留开头和结尾：一批片段的名字常常只有最后几个字不同（复审 B12）。
/// [width] 按半角字算，一个汉字算两个。
String shortName(String name, {int width = 40}) {
  int w(int c) => c > 0x2E7F ? 2 : 1;
  final chars = name.runes.toList();
  if (chars.fold(0, (n, c) => n + w(c)) <= width) return name;
  var used = 1, head = 0, tail = chars.length;
  while (head < tail) {
    // 前六成后四成。
    final front = used < width * 0.6, c = front ? chars[head] : chars[tail - 1];
    if (used + w(c) > width) break;
    used += w(c);
    front ? head++ : tail--;
  }
  return '${String.fromCharCodes(chars.take(head)).trimRight()}…${String.fromCharCodes(chars.skip(tail)).trimLeft()}';
}

/// 写进轻提示的几行：“文件名：原因”，多出来的写“另外 N 个也没成”。对话框里用能看全部的 [FailureList]。
String batchErrorLines(List<BatchError> errors, {int max = 2}) => [
  for (final e in errors.take(max)) '${shortName(e.name)}：${shortReason(e.reason)}',
  if (errors.length > max) '另外 ${errors.length - max} 个也没成',
].join('\n');

/// 一页自己排进队列、还没做完的任务。停止时只停这些（不碰别的页的任务），做好的留着（审查 R12）。
class PageJobs {
  /// [onAdd]：记下新任务后调（页面借此刷新，显示停止按钮）。
  PageJobs([this.onAdd]);

  final void Function()? onAdd;
  final Set<String> _ids = {};

  /// 有没做完的。
  bool get active => _ids.isNotEmpty;

  void add(Iterable<FfmpegJob> jobs) {
    _ids.addAll(jobs.map((j) => j.id));
    onAdd?.call();
  }

  void finish(Iterable<FfmpegJob> jobs) => _ids.removeAll(jobs.map((j) => j.id));

  /// 没做完的都取消；写了一半的文件由队列删掉。
  void stop(JobQueue? queue) => queue?.cancelMany(_ids);
}

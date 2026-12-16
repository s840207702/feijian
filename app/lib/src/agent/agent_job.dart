import 'dart:async';

import 'package:path/path.dart' as p;

/// 做不了的原因，原样告诉调用的 AI（它能照着改参数再试，或者转告用户）。
class AgentProblem implements Exception {
  const AgentProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 一次调用的结果。给 AI 看的是 [text]（一段中文，里面有成品的完整路径），给脚本用的是 [toJson]，两边内容一样。
class AgentResult {
  const AgentResult(
    this.summary, {
    this.outputs = const [],
    this.folder,
    this.failed = const [],
    this.notes = const [],
    this.detail = '',
    this.data = const {},
  });

  /// 一句话：做了什么、做好几个。
  final String summary;

  /// 成品的完整路径。
  final List<String> outputs;

  /// 成品都放在这个文件夹里（只有一个时没有）。
  final String? folder;

  /// 没做成的：哪个文件、为什么。
  final List<(String name, String reason)> failed;

  /// 跳过了哪些之类的提醒。
  final List<String> notes;

  /// 成品以外的内容，例如字幕全文、审出来的问题。
  final String detail;

  /// 同样的内容，给脚本用的数据。
  final Map<String, Object?> data;

  /// 一个都没做出来，又有失败的：算没做成。
  bool get isError => outputs.isEmpty && failed.isNotEmpty;

  /// 一次最多列几个成品：分割能切出几百段，全列出来 AI 读着费劲，给文件夹就够了。
  static const maxListed = 40;

  String get text => [
    summary,
    if (outputs.isNotEmpty) ...[
      if (folder != null) '成品文件夹：$folder',
      '成品${outputs.length > maxListed ? '（只列前 $maxListed 个，一共 ${outputs.length} 个）' : ''}：',
      for (final o in outputs.take(maxListed)) '- ${_short(o)}',
    ],
    if (failed.isNotEmpty) ...['没做成：', for (final (name, reason) in failed) '- $name：${reason.trim()}'],
    if (notes.isNotEmpty) ...['提醒：', for (final n in notes) '- $n'],
    if (detail.isNotEmpty) ...['', detail],
  ].join('\n');

  String _short(String path) {
    final f = folder;
    return f != null && outputs.length > 3 && p.isWithin(f, path) ? p.relative(path, from: f) : path;
  }

  Map<String, Object?> toJson() => {
    'ok': !isError,
    'summary': summary,
    'outputs': outputs,
    'folder': ?folder,
    if (failed.isNotEmpty)
      'failed': [
        for (final (name, reason) in failed) {'file': name, 'reason': reason},
      ],
    if (notes.isNotEmpty) 'notes': notes,
    ...data,
  };
}

/// 做到哪了：百分比和一句话。
typedef AgentProgress = ({int percent, String status});

/// 一件正在做（或排队）的活。
class AgentJob {
  AgentJob(this.id, this.title);

  /// 给 AI 用的编号，“接着等”时报这个号。
  final String id;

  /// 工具的中文名。
  final String title;

  bool started = false;
  final _done = Completer<AgentResult>();
  final _stops = <void Function()>[];
  bool _cancelled = false;

  bool get cancelled => _cancelled;
  bool get finished => _done.isCompleted;

  /// 做完的结果；做不了时是 [AgentProblem]。
  Future<AgentResult> get result => _done.future;

  /// 登记怎么停下来；已经叫停了就马上停。
  void onCancel(void Function() stop) {
    _cancelled ? stop() : _stops.add(stop);
  }

  void cancel() {
    if (_cancelled || finished) return;
    _cancelled = true;
    for (final s in [..._stops]) {
      s();
    }
  }

  /// 已经叫停了就不往下做。
  void check() {
    if (_cancelled) throw const AgentProblem('已停下');
  }

  Future<void> run(Future<AgentResult> Function(AgentJob job) work) async {
    started = true;
    try {
      check();
      _done.complete(await work(this));
    } on AgentProblem catch (e) {
      _done.completeError(e);
    } catch (e) {
      _done.completeError(AgentProblem('出错了：$e'));
    }
  }
}

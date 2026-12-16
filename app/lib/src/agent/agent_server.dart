import 'dart:async';
import 'dart:convert';

import 'agent_args.dart';
import 'agent_job.dart';

/// MCP 服务（本机，走标准输入输出，一行一条 JSON-RPC）：AI 工具把非剪当小程序启动，问有哪些工具、调哪个。
///
/// * 一次只做一件，后来的排队（导出本来就吃满电脑，几件一起只会更慢）；
/// * 多数 AI 工具等一会儿没回音就当失败（Codex 是 60 秒），所以到 [waitLimit] 还没做完就先回“还在做”，
///   让 AI 用 `wait_job` 接着等；Claude Code 不限时间，一直等到做完；
/// * AI 那边点了停止，活也跟着停，做了一半的文件会删掉。
class AgentServer {
  AgentServer({
    required List<AgentTool> tools,
    required this.send,
    required this.progress,
    this.version = '',
    this.waitLimit,
    this.onBusy,
  }) : tools = {for (final t in tools) t.name: t};

  final Map<String, AgentTool> tools;
  final void Function(String line) send;

  /// 正在做的那件做到哪了。
  final AgentProgress Function() progress;
  final String version;

  /// 指定等多久先回话（`--wait=秒`）；不给就看是哪个 AI 工具。
  final Duration? waitLimit;

  /// 有活要干了、都干完了。
  final void Function(bool busy)? onBusy;
  var _open = 0;

  static const defaultWait = Duration(seconds: 50);
  static const protocolVersions = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'];
  static const waitTool = 'wait_job';

  static const instructions =
      '非丨剪：装在用户这台电脑上的视频小工具箱，转换、分割、混剪、去停顿去口误、多机位对齐、字幕、水印、手机壳、运镜、整理、'
      '音频处理、发布前审片都在本机完成。\n'
      '- 路径都写完整路径，可以给文件，也可以给文件夹（连子文件夹一起处理）。\n'
      '- 原文件不动，成品另存。没指定 output_dir 就放在软件里设的位置（多半是桌面）。\n'
      '- 参数里的中文选项和软件界面上的字一样，用户说“用紧凑那档”就填“紧凑”。不给的按软件默认。\n'
      '- 返回“还在做”时用 wait_job 接着等，不要重新调一次。\n'
      '- 整理（tidy_apply）会挪动原文件：先用 tidy_plan 出方案给用户看，用户同意了再挪。';

  var _client = '';
  var _serial = 0;
  Future<void> _tail = Future.value();
  final _jobs = <String, AgentJob>{};

  /// 哪个请求在等哪件活，点停止时用。
  final _waiting = <Object, AgentJob>{};
  final _stopped = <Object>{};

  Duration? get _limit => waitLimit ?? (_client.contains('claude-code') ? null : defaultWait);

  List<Map<String, Object?>> get toolList => [
    for (final t in tools.values) t.toJson(),
    AgentTool(
      name: waitTool,
      title: '接着等',
      about: '上一个工具说“还在做”时，用它接着等结果。给上次返回的编号。',
      params: {'job': AgentParam.text('编号，例如 j3', required: true)},
      run: (_, _) async => const AgentResult(''),
      readOnly: true,
    ).toJson(),
  ];

  /// 收到一行。不会抛异常：出错都写成回复。
  Future<void> receive(String line) async {
    if (line.trim().isEmpty) return;
    final Object? msg;
    try {
      msg = jsonDecode(line);
    } on FormatException {
      return _error(null, -32700, '不是 JSON');
    }
    if (msg is! Map) return _error(null, -32600, '要是一个对象');
    final id = msg['id'], method = msg['method'], params = msg['params'];
    if (method is! String) {
      // 对方回我们的消息（我们不问它什么）：不用管。
      if (!msg.containsKey('result') && !msg.containsKey('error')) _error(id, -32600, '缺 method');
      return;
    }
    if (id == null) return _notified(method, params is Map ? params : const {});
    try {
      switch (method) {
        case 'initialize':
          final p = params is Map ? params : const {};
          if (p['clientInfo'] case {'name': final String name}) _client = name.toLowerCase();
          final want = p['protocolVersion'];
          _reply(id, {
            'protocolVersion': protocolVersions.contains(want) ? want : protocolVersions.first,
            'capabilities': {'tools': <String, Object?>{}},
            'serverInfo': {'name': 'feijian', 'title': '非丨剪', 'version': version.isEmpty ? '0' : version},
            'instructions': instructions,
          });
        case 'ping':
          _reply(id, const {});
        case 'tools/list':
          _reply(id, {'tools': toolList});
        case 'tools/call':
          await _call(id, params is Map ? params : const {});
        default:
          _error(id, -32601, '没有这个方法：$method');
      }
    } catch (e) {
      _error(id, -32603, '$e');
    }
  }

  void _notified(String method, Map params) {
    if (method != 'notifications/cancelled') return;
    final id = params['requestId'];
    final job = _waiting[id];
    if (id == null || job == null) return;
    _stopped.add(id as Object);
    job.cancel();
  }

  Future<void> _call(Object id, Map params) async {
    final name = params['name'];
    final token = params['_meta'] is Map ? (params['_meta'] as Map)['progressToken'] : null;
    if (name == waitTool) {
      final args = params['arguments'];
      final job = _jobs[args is Map ? '${args['job']}' : ''];
      if (job == null) return _answer(id, '没有这件活（可能结果已经取走了）。', error: true);
      return _wait(id, job, token);
    }
    final tool = tools[name];
    if (tool == null) return _error(id, -32602, '没有这个工具：$name');
    final job = AgentJob('j${++_serial}', tool.title);
    final AgentArgs args;
    try {
      args = AgentArgs(tool.params, params['arguments']);
    } on AgentProblem catch (e) {
      return _answer(id, e.message, error: true);
    }
    _jobs[job.id] = job;
    // 没人等的时候出错也不能变成没接住的异常。
    unawaited(job.result.then((_) {}, onError: (_) {}));
    if (_open++ == 0) onBusy?.call(true);
    _tail = _tail.then((_) => job.run((j) => tool.run(args, j))).whenComplete(() {
      if (--_open == 0) onBusy?.call(false);
    });
    await _wait(id, job, token);
  }

  Future<void> _wait(Object id, AgentJob job, Object? token) async {
    _waiting[id] = job;
    var last = -1;
    final ticker = token == null
        ? null
        : Timer.periodic(const Duration(seconds: 1), (_) {
            if (!job.started || job.finished) return;
            final now = progress();
            // 协议要求进度只增不减。
            if (now.percent <= last) return;
            last = now.percent;
            _send({
              'method': 'notifications/progress',
              'params': {'progressToken': token, 'progress': last, 'total': 100, 'message': _doing(job, now)},
            });
          });
    try {
      final limit = _limit;
      final r = await (limit == null ? job.result : job.result.timeout(limit));
      _jobs.remove(job.id);
      if (!_stopped.contains(id)) _answer(id, r.text, error: r.isError);
    } on TimeoutException {
      if (_stopped.contains(id)) return;
      final what = job.started ? '还在做：${_doing(job, progress())}' : '前面还有一件没做完，这件在排队';
      _answer(id, '$what。\n编号 ${job.id}。接着用 $waitTool 等结果（参数 {"job": "${job.id}"}），不要重新调。');
    } on AgentProblem catch (e) {
      _jobs.remove(job.id);
      if (!_stopped.contains(id)) _answer(id, e.message, error: true);
    } finally {
      ticker?.cancel();
      _waiting.remove(id);
      _stopped.remove(id);
    }
  }

  static String _doing(AgentJob job, AgentProgress now) =>
      [job.title, '${now.percent}%', if (now.status.isNotEmpty) now.status].join(' · ');

  /// AI 那边退出了：没做完的都停下。
  Future<void> close() async {
    for (final j in [..._jobs.values]) {
      j.cancel();
    }
    await _tail.timeout(const Duration(seconds: 5), onTimeout: () {});
  }

  void _answer(Object id, String text, {bool error = false}) => _reply(id, {
    'content': [
      {'type': 'text', 'text': text},
    ],
    'isError': error,
  });

  void _reply(Object id, Map<String, Object?> result) => _send({'id': id, 'result': result});

  void _error(Object? id, int code, String message) => _send({
    'id': id,
    'error': {'code': code, 'message': message},
  });

  void _send(Map<String, Object?> msg) => send(jsonEncode({'jsonrpc': '2.0', ...msg}));
}

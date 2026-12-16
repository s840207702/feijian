import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter/widgets.dart';

import '../services/app_progress.dart';
import '../services/app_settings.dart';
import '../services/desktop_paths.dart';
import '../services/desktop_window.dart' show kAppVersion;
import '../services/engine_service.dart';
import '../services/file_clipboard.dart';
import 'agent_args.dart';
import 'agent_job.dart';
import 'agent_presence.dart';
import 'agent_server.dart';
import 'agent_tools.dart';

/// 给 AI 调用的三种启动方式，都不开窗口（各平台的启动代码也认这几个参数）：
///
/// * `--mcp`：一直开着，AI 工具从标准输入输出跟它说话（见 [AgentServer]）；
/// * `--call 工具名 '{"参数": …}'`：做一件就退出，结果是一段 JSON；
/// * `--tools`：列出有哪些工具、各要什么参数。
const agentFlags = {'--mcp', '--call', '--tools'};

bool isAgentLaunch(List<String> args) => args.any(agentFlags.contains);

/// 标准输出只放结果，程序里别处 print 的改到标准错误，免得混进去。
Future<void> runAgent(List<String> args) =>
    runZoned(() => _run(args), zoneSpecification: ZoneSpecification(print: (_, _, _, line) => stderr.writeln(line)));

Future<void> _run(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (d) => stderr.writeln(d.exceptionAsString());
  // 后台干活：不弹文件夹、不动用户的剪贴板。
  DesktopPaths.suppressAutoReveal = true;
  FileClipboard.enabled = false;

  final engine = () async {
    await DesktopPaths.init();
    return EngineService.create();
  }();
  final meter = AgentMeter(engine);
  final tools = AgentTools(() {
    // 用户可能刚在软件里改过存放位置、机型：每次都重新读设置。
    AppSettings.instance = AppSettings(AppSettings.instance.file);
    meter.restart();
    return engine;
  }).all;

  if (args.contains('--tools')) {
    stdout.writeln(const JsonEncoder.withIndent('  ').convert([for (final t in tools) t.toJson()]));
    return _quit(0);
  }
  final call = args.indexOf('--call');
  if (call >= 0) return _quit(await _callOnce(tools, args.sublist(call + 1), meter));

  final wait = args.where((a) => a.startsWith('--wait=')).firstOrNull;
  final seconds = wait == null ? null : int.tryParse(wait.substring('--wait='.length));
  final presence = AgentPresence()..mark(busy: false);
  final server = AgentServer(
    tools: tools,
    version: kAppVersion,
    progress: () => meter.now,
    send: stdout.writeln,
    onBusy: (busy) => presence.mark(busy: busy),
    waitLimit: seconds == null || seconds <= 0 ? null : Duration(seconds: seconds),
  );
  await for (final line in stdin.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter())) {
    unawaited(server.receive(line));
  }
  // 那边关了：停下没做完的再走，不留做了一半的文件。
  await server.close();
  presence.leave();
  return _quit(0);
}

Future<int> _callOnce(List<AgentTool> tools, List<String> args, AgentMeter meter) async {
  int fail(String why) {
    stdout.writeln(jsonEncode({'ok': false, 'summary': why}));
    return 1;
  }

  final tool = tools.where((t) => t.name == args.firstOrNull).firstOrNull;
  if (tool == null) return fail('用法：--call 工具名 \'{"参数": …}\'。工具有：${tools.map((t) => t.name).join('、')}');
  final job = AgentJob('1', tool.title);
  var last = '';
  final ticker = Timer.periodic(const Duration(seconds: 1), (_) {
    final now = '${meter.now.percent}% ${meter.now.status}';
    if (now != last) stderr.writeln(last = now);
  });
  try {
    final given = AgentArgs(tool.params, args.length > 1 ? jsonDecode(args[1]) : null);
    unawaited(job.run((j) => tool.run(given, j)));
    final r = await job.result;
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(r.toJson()));
    return r.isError ? 1 : 0;
  } on FormatException {
    return fail('参数不是 JSON');
  } on AgentProblem catch (e) {
    return fail(e.message);
  } finally {
    ticker.cancel();
  }
}

Future<void> _quit(int code) async {
  await stdout.flush();
  exit(code);
}

/// 这一件做到哪了：导出走任务队列，识别、分析走 [AppProgress]，哪个更新得晚看哪个（和软件顶上的进度条一样）。
class AgentMeter {
  AgentMeter(Future<EngineService> engine) {
    unawaited(engine.then((e) => _queue = e.queue, onError: (Object _) => null));
  }

  JobQueue? _queue;
  Set<String> _before = const {};

  /// 新的一件开始：之前的任务不算在内。
  void restart() {
    _before = {for (final j in _queue?.jobs ?? const <JobState>[]) j.job.id};
    AppProgress.reset();
  }

  AgentProgress get now {
    final jobs = [
      for (final j in _queue?.jobs ?? const <JobState>[])
        if (!_before.contains(j.job.id)) j,
    ];
    final app = AppProgress.current.value;
    if (jobs.any((j) => !j.isFinished)) {
      final done = jobs.where((j) => j.isFinished).length;
      final sum = jobs.fold(0.0, (s, j) => s + (j.isFinished ? 1 : j.progress ?? 0));
      return (
        percent: (sum / jobs.length * 100).floor().clamp(0, 99),
        status: jobs.length == 1 ? '正在导出' : '正在导出，做好 $done/${jobs.length}',
      );
    }
    return (percent: app?.percent ?? 0, status: app?.status ?? '');
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;

import 'http_fetcher.dart';

/// 模型调用失败，[message] 直接给用户看。
class LlmException implements Exception {
  LlmException(this.message, {this.needsLogin = false});
  final String message;

  /// 本机命令行助手没登录、或登录的账号订阅用不了：重新登录（换个账号）能解决。
  final bool needsLogin;
  @override
  String toString() => message;
}

/// 用户点了取消。
class LlmCancelled implements Exception {
  const LlmCancelled();
}

/// 取消一次调用：网络请求立即断开，本机命令行连同它启动的子进程一起结束。
class LlmCancelToken {
  bool _cancelled = false;
  final _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      l();
    }
    _listeners.clear();
  }

  /// 取消时要做的事（例如断开连接、结束子进程）。已经取消时立即执行。
  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const LlmCancelled();
  }
}

/// 一个能对话的模型。
abstract interface class LlmClient {
  /// 给用户看的名字，例如“DeepSeek · deepseek-chat”。
  String get label;

  /// 是否是本机命令行（比接口慢，等待提示不同）。
  bool get isLocalCli;

  /// 返回模型最后一条回答的文字。[jsonOutput] 为 true 时要求只回 JSON。
  Future<String> chat(List<LlmMessage> messages, {bool jsonOutput = false, LlmCancelToken? cancel});
}

/// OpenAI 兼容的 `/chat/completions` 接口：DeepSeek、豆包（火山方舟）和大多数国内模型都支持。
class OpenAiCompatibleClient implements LlmClient {
  OpenAiCompatibleClient({
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    required this.providerName,
    this.maxTokens = 8192,
    HttpFetcher? fetcher,
  }) : _fetcher = fetcher ?? HttpFetcher(timeout: const Duration(seconds: 240));

  final String baseUrl;
  final String apiKey;
  final String model;
  final String providerName;

  /// 一次最多回多少 token。DeepSeek、豆包默认只有 4096，6 套方案带英文提示词会被截断，所以显式要 8192。
  final int maxTokens;
  final HttpFetcher _fetcher;

  @override
  String get label => '$providerName · $model';

  @override
  bool get isLocalCli => false;

  String get _endpoint {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return base.endsWith('/chat/completions') ? base : '$base/chat/completions';
  }

  @override
  Future<String> chat(List<LlmMessage> messages, {bool jsonOutput = false, LlmCancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final body = <String, Object?>{
      'model': model,
      'messages': [
        for (final m in messages) {'role': m.role, 'content': m.content},
      ],
      'stream': false,
      'max_tokens': maxTokens,
      if (jsonOutput) 'response_format': {'type': 'json_object'},
    };
    Future<FetchResponse> post(Map<String, Object?> b) {
      cancel?.throwIfCancelled();
      return _fetcher.postJson(
        _endpoint,
        b,
        headers: {'Authorization': 'Bearer $apiKey'},
        onAbortable: (abort) => cancel?.onCancel(abort),
      );
    }

    FetchResponse r;
    try {
      r = await post(body);
      // 有的模型不支持 response_format 或这么大的 max_tokens：去掉不支持的那项再试一次。
      for (final key in ['response_format', 'max_tokens']) {
        if (r.statusCode == 400 && body.containsKey(key) && r.text.contains(key)) {
          body.remove(key);
          r = await post(body);
        }
      }
    } on LlmCancelled {
      rethrow;
    } catch (e) {
      if (cancel?.isCancelled ?? false) throw const LlmCancelled();
      throw switch (e) {
        TimeoutException() => LlmException('$providerName 太久没有回应，请稍后再试'),
        SocketException(:final message) => LlmException('连不上 $providerName：$message'),
        HttpException(:final message) => LlmException('连不上 $providerName：$message'),
        ArgumentError() || FormatException() => LlmException('接口地址不对：$baseUrl'),
        _ => LlmException('连不上 $providerName：$e'),
      };
    }
    cancel?.throwIfCancelled();
    if (r.statusCode >= 400) throw LlmException(_describeError(r));
    Map? choice;
    try {
      choice = ((r.json as Map)['choices'] as List).first as Map;
    } catch (_) {}
    final content = (choice?['message'] as Map?)?['content'];
    if (choice?['finish_reason'] == 'length') {
      throw LlmException('$providerName 的回答太长被截断了。可以换一个能回更长内容的模型，或少填一些文案再试');
    }
    if (content is String && content.trim().isNotEmpty) return content;
    throw LlmException('$providerName 返回的内容看不懂（HTTP ${r.statusCode}）');
  }

  String _describeError(FetchResponse r) {
    var detail = '';
    try {
      final err = (r.json as Map)['error'];
      detail = err is Map ? '${err['message'] ?? ''}' : '${err ?? ''}';
    } catch (_) {}
    final hint = switch (r.statusCode) {
      401 || 403 => 'key 不对或已失效',
      402 => '账户余额不足',
      404 => '接口地址或模型名不对',
      429 => '请求太频繁或额度用完了',
      _ => '服务出错（HTTP ${r.statusCode}）',
    };
    return detail.isEmpty ? '$providerName：$hint' : '$providerName：$hint（$detail）';
  }
}

/// 本机已登录的命令行助手。
enum CliAgentKind {
  codex('Codex', ['codex']),
  claude('Claude Code', ['claude']),

  /// 谷歌官方的 Gemini CLI 叫 `gemini`；Antigravity 自带的命令行叫 `agy`，两个都认，先找 `gemini`。
  gemini('Gemini', ['gemini', 'agy']);

  const CliAgentKind(this.label, this.commands);
  final String label;

  /// 可能的命令名，按优先顺序。
  final List<String> commands;

  String get command => commands.first;
}

/// 非剪启动的所有命令行进程。退出非剪时一起结束，免得在后台继续用掉订阅额度。
abstract final class CliProcesses {
  static final _running = <Process>{};

  /// 启动后交给上层（App 里接的是 Windows 上跟着非剪一起结束）：闪退、被任务管理器结束时 [killAll] 来不及跑。
  static void Function(Process process)? onStart;

  static void track(Process process) {
    onStart?.call(process);
    _running.add(process);
    process.exitCode.whenComplete(() => _running.remove(process));
  }

  static int get count => _running.length;

  /// 结束全部（退出时调用）。
  static Future<void> killAll() => Future.wait([for (final p in List.of(_running)) killTree(p)]);

  /// 结束进程和它启动的子进程（Codex 等会再起 node、出图进程）。
  static Future<void> killTree(Process process) async {
    try {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/T', '/F', '/PID', '${process.pid}']);
      } else {
        await Process.run('pkill', ['-TERM', '-P', '${process.pid}']);
        process.kill();
      }
    } catch (_) {
      process.kill();
    }
  }

  /// Windows 上 `.cmd` / `.bat` 只能经命令行解释器启动。参数里只放固定的开关和临时文件路径，
  /// 用户写的内容一律走标准输入或文件，不会被解释器当成命令。
  static bool needsShell(String executable) {
    final ext = p.extension(executable).toLowerCase();
    return Platform.isWindows && (ext == '.cmd' || ext == '.bat');
  }
}

/// 调用本机的 Codex / Claude Code / Gemini（走用户自己的订阅或账号）。
///
/// 都在一个空的临时文件夹里运行，只读、不保存会话、不让它改文件；提示词通过标准输入或临时文件交给它，
/// 不放在命令行参数里（Windows 命令行有长度限制，`.cmd` 还会被解释器解析）。
class CliAgentClient implements LlmClient {
  CliAgentClient(this.kind, this.executable, {this.timeout = const Duration(minutes: 10)});

  final CliAgentKind kind;
  final String executable;
  final Duration timeout;

  @override
  String get label => '本机 ${kind.label}';

  @override
  bool get isLocalCli => true;

  bool get _isAgy => p.basenameWithoutExtension(executable).toLowerCase() == 'agy';

  static const _promptFile = 'prompt.md';
  static const _agyInstruction = '请读取当前目录下的 prompt.md，严格按其中的要求回答。只输出回答本身，不要创建或修改任何文件。';
  static const _geminiInstruction = '请严格按上面的要求回答，只输出回答本身。';

  /// 各家命令的参数（只有固定开关和临时文件路径）。提示词怎么交给它见 [chat]。
  List<String> argsFor(String workDir, String outFile) => switch (kind) {
    CliAgentKind.codex => [
      'exec',
      '--skip-git-repo-check',
      '--ephemeral',
      '-s',
      'read-only',
      '-C',
      workDir,
      '-o',
      outFile,
      '-',
    ],
    CliAgentKind.claude => ['-p', '--output-format', 'text', '--tools', '', '--no-session-persistence'],
    // Antigravity 的 agy 不读标准输入：提示词写进临时文件夹里的 prompt.md，让它读这个文件。-p 必须放最后。
    CliAgentKind.gemini when _isAgy => [
      '--sandbox',
      '--disable-slash-commands',
      '--output-format',
      'text',
      '--add-dir',
      workDir,
      '-p',
      _agyInstruction,
    ],
    // 官方 gemini：标准输入的内容会放在 -p 的话前面。
    CliAgentKind.gemini => ['--output-format', 'text', '-p', _geminiInstruction],
  };

  @override
  Future<String> chat(List<LlmMessage> messages, {bool jsonOutput = false, LlmCancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final system = messages.where((m) => m.role == 'system').map((m) => m.content).join('\n\n');
    final dialog = messages.where((m) => m.role != 'system').toList();
    // 命令行一次只收一段话：多轮对话（格式不对重问时）按顺序写成一段。
    final user = dialog.length == 1
        ? dialog.single.content
        : [for (final m in dialog) '${m.role == 'user' ? '【用户】' : '【你上一次的回答】'}\n${m.content}'].join('\n\n');
    final prompt = system.isEmpty ? user : '$system\n\n==========\n\n$user';
    final tmp = await Directory.systemTemp.createTemp('feijian_llm_');
    try {
      final outFile = p.join(tmp.path, 'answer.txt');
      final viaFile = kind == CliAgentKind.gemini && _isAgy;
      if (viaFile) await File(p.join(tmp.path, _promptFile)).writeAsString(prompt);
      final Process process;
      try {
        process = await Process.start(
          executable,
          argsFor(tmp.path, outFile),
          workingDirectory: tmp.path,
          environment: cliEnvironment(),
          runInShell: CliProcesses.needsShell(executable),
        );
      } on ProcessException catch (e) {
        throw LlmException('启动 ${kind.label} 失败：${e.message}');
      }
      CliProcesses.track(process);
      cancel?.onCancel(() => CliProcesses.killTree(process));
      final stdout = process.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
      final stderr = process.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
      try {
        if (!viaFile) process.stdin.add(utf8.encode(prompt));
        await process.stdin.close();
      } catch (_) {
        // 进程一启动就退出时写不进去，下面按退出码报错。
      }
      final int code;
      try {
        code = await process.exitCode.timeout(timeout);
      } on TimeoutException {
        await CliProcesses.killTree(process);
        throw LlmException('${kind.label} 超过 ${timeout.inMinutes} 分钟没有完成');
      }
      cancel?.throwIfCancelled();
      final out = await stdout.timeout(const Duration(seconds: 10), onTimeout: () => '');
      final err = await stderr.timeout(const Duration(seconds: 10), onTimeout: () => '');
      final answer = switch (kind) {
        CliAgentKind.codex => File(outFile).existsSync() ? await File(outFile).readAsString() : '',
        CliAgentKind.claude || CliAgentKind.gemini => out,
      };
      if (code != 0 || answer.trim().isEmpty) {
        final tail = (err.trim().isEmpty ? out : err).trim().split('\n').where((l) => l.trim().isNotEmpty);
        final last = tail.isEmpty ? '' : '：${tail.last}';
        final problem = cliProblem(kind, '$err\n$out');
        // 认得出的常见问题：直接说中文的原因和办法，英文原话放在最后备查。
        if (problem != null) {
          throw LlmException(
            '${problem.message}${last.isEmpty ? '' : '\n\n${kind.label} 的原话$last'}',
            needsLogin: problem.needsLogin,
          );
        }
        throw LlmException('${kind.label} 没有给出回答（退出码 $code）$last');
      }
      return answer;
    } finally {
      unawaited(tmp.delete(recursive: true).then((_) {}, onError: (_) {}));
    }
  }

  /// 常见失败：中文的原因和办法（命令行助手的报错是英文的）。认不出来返回 null。
  static ({String message, bool needsLogin})? cliProblem(CliAgentKind kind, String log) {
    final text = log.toLowerCase();
    bool has(String s) => text.contains(s);
    final account = switch (kind) {
      CliAgentKind.codex => 'ChatGPT',
      CliAgentKind.claude => 'Claude',
      CliAgentKind.gemini => 'Google',
    };
    if (has('not logged in') ||
        has('login') && has('required') ||
        has('please log in') ||
        has('please login') ||
        has('unauthorized') ||
        has('authentication') && (has('failed') || has('expired') || has('error')) ||
        has('invalid') && has('token') ||
        has('401')) {
      return (message: '${kind.label} 还没登录，或者登录过期了。重新登录一次 $account 账号就行。', needsLogin: true);
    }
    if (has('past due') ||
        has('billing') ||
        has("can't use your") && has('subscription') ||
        has('subscription') && (has('expired') || has('inactive') || has('cancel')) ||
        has('payment')) {
      return (message: '${kind.label} 现在登录的 $account 账号订阅用不了（多半是到期或欠费）。给这个账号续费，或者换一个有订阅的账号登录。', needsLogin: true);
    }
    if (has('usage limit') ||
        has('rate limit') ||
        has('quota') ||
        has('too many requests') ||
        has('429') ||
        has('limit reached') ||
        has('resource_exhausted')) {
      return (message: '$account 订阅的额度暂时用完了。等额度恢复后再试，或者先换一个 AI 模型。', needsLogin: false);
    }
    if (has('model') && (has('not supported') || has('does not exist') || has('not found'))) {
      return (
        message:
            '${kind.label} 自己的设置里选的模型用不了（常见于命令行版本太旧，或账号不支持这个模型）。'
            '在终端里运行 ${kind.command} 换一个模型，或者先升级 ${kind.label}。',
        needsLogin: false,
      );
    }
    if (has('enotfound') ||
        has('econnrefused') ||
        has('econnreset') ||
        has('etimedout') ||
        has('network') ||
        has('fetch failed') ||
        has('connection') && (has('refused') || has('reset') || has('timed out') || has('error')) ||
        has('dns')) {
      return (message: '${kind.label} 没连上它的服务器。检查网络（多数情况需要开着代理），再试一次。', needsLogin: false);
    }
    return null;
  }

  /// 从“访达”打开的程序拿不到终端里的 PATH，补上常见位置，Codex / Claude Code 才能找到 node 等依赖。
  /// Windows 的变量名可能是 `Path`、分隔符是分号，按平台处理。
  static Map<String, String> cliEnvironment([Map<String, String>? base, bool? windows]) {
    final isWindows = windows ?? Platform.isWindows;
    final env = Map.of(base ?? Platform.environment);
    final key = env.keys.firstWhere((k) => k.toUpperCase() == 'PATH', orElse: () => 'PATH');
    final sep = isWindows ? ';' : ':';
    final current = (env[key] ?? (isWindows ? '' : '/usr/bin:/bin')).split(sep).where((s) => s.isNotEmpty).toList();
    final extra = isWindows
        ? [
            if (env['APPDATA'] case final appData?) p.windows.join(appData, 'npm'),
            if (env['USERPROFILE'] case final home?) p.windows.join(home, '.local', 'bin'),
          ]
        : [
            if (env['HOME'] case final home?) ...[
              p.posix.join(home, '.local', 'bin'),
              p.posix.join(home, '.npm-global', 'bin'),
              p.posix.join(home, '.bun', 'bin'),
            ],
            '/opt/homebrew/bin',
            '/usr/local/bin',
          ];
    env[key] = [...current, ...extra.where((e) => !current.contains(e))].join(sep);
    return env;
  }

  /// 找本机的命令；找不到返回 null。
  static Future<String?> locate(CliAgentKind kind, {Map<String, String>? environment}) async {
    for (final command in kind.commands) {
      final found = await _locateCommand(command, environment);
      if (found != null) return found;
    }
    return null;
  }

  static Future<String?> _locateCommand(String command, Map<String, String>? environment) async {
    final env = cliEnvironment(environment);
    if (Platform.isWindows) {
      // npm 装的是 .cmd，独立安装包多是 .exe：两种都认，优先 .exe。
      try {
        final r = await Process.run('where', [command], environment: env);
        if (r.exitCode != 0) return null;
        final lines = '${r.stdout}'.split(RegExp(r'\r?\n')).map((l) => l.trim()).where((l) => l.isNotEmpty);
        for (final ext in ['.exe', '.cmd', '.bat']) {
          final hit = lines.where((l) => l.toLowerCase().endsWith(ext)).firstOrNull;
          if (hit != null) return hit;
        }
      } catch (_) {}
      return null;
    }
    final key = env.keys.firstWhere((k) => k.toUpperCase() == 'PATH', orElse: () => 'PATH');
    for (final dir in (env[key] ?? '').split(':')) {
      if (dir.isEmpty) continue;
      final candidate = p.join(dir, command);
      if (File(candidate).existsSync()) return candidate;
    }
    try {
      final shell = env['SHELL'] ?? '/bin/zsh';
      final r = await Process.run(shell, ['-lc', 'command -v $command']).timeout(const Duration(seconds: 8));
      final path = '${r.stdout}'.trim().split('\n').last.trim();
      if (r.exitCode == 0 && path.startsWith('/') && File(path).existsSync()) return path;
    } catch (_) {}
    return null;
  }
}

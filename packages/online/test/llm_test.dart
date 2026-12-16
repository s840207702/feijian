import 'dart:convert';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 本地假接口：记录请求，按 [respond] 返回。
class FakeApi {
  late HttpServer server;
  final bodies = <Map<String, Object?>>[];
  final auth = <String?>[];
  late (int, Object) Function(Map<String, Object?> body) respond;
  Duration delay = Duration.zero;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = (jsonDecode(await utf8.decodeStream(req)) as Map).cast<String, Object?>();
      bodies.add(body);
      auth.add(req.headers.value('authorization'));
      await Future<void>.delayed(delay);
      final (code, json) = respond(body);
      req.response
        ..statusCode = code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(json));
      await req.response.close();
    });
  }

  String get base => 'http://127.0.0.1:${server.port}/v1';
}

Map<String, Object> _answer(String content, {String finish = 'stop'}) => {
  'choices': [
    {
      'message': {'role': 'assistant', 'content': content},
      'finish_reason': finish,
    },
  ],
};

void main() {
  group('OpenAiCompatibleClient', () {
    late FakeApi api;
    setUp(() async {
      api = FakeApi();
      await api.start();
    });
    tearDown(() => api.server.close(force: true));

    OpenAiCompatibleClient client() => OpenAiCompatibleClient(
      baseUrl: '${api.base}/',
      apiKey: 'sk-test',
      model: 'deepseek-chat',
      providerName: 'DeepSeek',
    );

    test('按 OpenAI 格式发送，带 key 和 JSON 模式', () async {
      api.respond = (_) => (200, _answer('{"ok":true}'));
      final r = await client().chat(const [LlmMessage('system', '方法'), LlmMessage('user', '内容')], jsonOutput: true);
      expect(r, '{"ok":true}');
      expect(api.auth.single, 'Bearer sk-test');
      final body = api.bodies.single;
      expect(body['model'], 'deepseek-chat');
      expect(body['response_format'], {'type': 'json_object'});
      expect(body['max_tokens'], 8192, reason: 'DeepSeek、豆包默认 4096，6 套方案会被截断');
      expect((body['messages'] as List).first, {'role': 'system', 'content': '方法'});
    });

    test('key 不对时给出能看懂的错误', () async {
      api.respond = (_) => (
        401,
        {
          'error': {'message': 'Authentication Fails'},
        },
      );
      await expectLater(
        client().chat(const [LlmMessage('user', 'hi')]),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            allOf(contains('key 不对'), contains('Authentication Fails')),
          ),
        ),
      );
    });

    test('不支持 response_format 时去掉再试一次', () async {
      api.respond = (body) => body.containsKey('response_format')
          ? (
              400,
              {
                'error': {'message': 'response_format is not supported'},
              },
            )
          : (200, _answer('好'));
      expect(await client().chat(const [LlmMessage('user', 'hi')], jsonOutput: true), '好');
      expect(api.bodies, hasLength(2));
      expect(api.bodies.last.containsKey('response_format'), isFalse);
    });

    test('不支持 max_tokens 时去掉再试一次', () async {
      api.respond = (body) => body.containsKey('max_tokens')
          ? (
              400,
              {
                'error': {'message': 'max_tokens is too large'},
              },
            )
          : (200, _answer('好'));
      expect(await client().chat(const [LlmMessage('user', 'hi')]), '好');
      expect(api.bodies.last.containsKey('max_tokens'), isFalse);
    });

    test('回答被截断时直接说明，不当成格式问题重问', () async {
      api.respond = (_) => (200, _answer('{"plans": [', finish: 'length'));
      await expectLater(
        client().chat(const [LlmMessage('user', 'hi')]),
        throwsA(isA<LlmException>().having((e) => e.message, 'message', contains('截断'))),
      );
    });

    test('取消会马上断开正在等的请求', () async {
      api
        ..delay = const Duration(seconds: 5)
        ..respond = (_) => (200, _answer('好'));
      final cancel = LlmCancelToken();
      final watch = Stopwatch()..start();
      Future<void>.delayed(const Duration(milliseconds: 200), cancel.cancel);
      await expectLater(client().chat(const [LlmMessage('user', 'hi')], cancel: cancel), throwsA(isA<LlmCancelled>()));
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)), reason: '不能等到服务器回应才收起');
    });

    test('取消后丢弃结果', () async {
      api.respond = (_) => (200, _answer('好'));
      final cancel = LlmCancelToken()..cancel();
      await expectLater(client().chat(const [LlmMessage('user', 'hi')], cancel: cancel), throwsA(isA<LlmCancelled>()));
    });
  });

  test('命令行助手常见报错给出中文的原因和办法', () {
    String? say(CliAgentKind k, String log) => CliAgentClient.cliProblem(k, log)?.message;
    expect(
      say(
        CliAgentKind.codex,
        "ERROR: The 'gpt-6.2-astra' model is not supported when using Codex with a ChatGPT account.",
      ),
      contains('选的模型用不了'),
    );
    final login = CliAgentClient.cliProblem(CliAgentKind.claude, 'Error: Not logged in. Please run /login')!;
    expect(login.message, contains('还没登录'));
    expect(login.needsLogin, isTrue);
    final billing = CliAgentClient.cliProblem(
      CliAgentKind.claude,
      "Claude Code can't use your Claude subscription, usually because a payment is past due · Pay or renew at …",
    )!;
    expect(billing.message, contains('订阅用不了'));
    expect(billing.message, contains('换一个有订阅的账号登录'));
    expect(billing.needsLogin, isTrue);
    final quota = CliAgentClient.cliProblem(CliAgentKind.codex, "You've hit your usage limit. Try again at 3pm.")!;
    expect(quota.message, contains('额度暂时用完了'));
    expect(quota.needsLogin, isFalse);
    expect(say(CliAgentKind.gemini, 'Error: getaddrinfo ENOTFOUND generativelanguage.googleapis.com'), contains('没连上'));
    expect(CliAgentClient.cliProblem(CliAgentKind.codex, 'something else'), isNull);
  });

  group('接通订阅', () {
    test('从“查登录状态”的输出判断登录了没有', () {
      expect(
        CliSetup.parseStatus(CliAgentKind.claude, 0, '{\n  "loggedIn": true,\n  "authMethod": "claude.ai"\n}'),
        CliLogin.loggedIn,
      );
      expect(CliSetup.parseStatus(CliAgentKind.claude, 1, '{"loggedIn": false}'), CliLogin.loggedOut);
      expect(
        CliSetup.parseStatus(CliAgentKind.claude, 1, 'unknown command auth'),
        CliLogin.unknown,
        reason: '旧版本没有这个命令',
      );
      expect(CliSetup.parseStatus(CliAgentKind.codex, 0, 'Logged in using ChatGPT'), CliLogin.loggedIn);
      expect(CliSetup.parseStatus(CliAgentKind.codex, 1, 'Not logged in'), CliLogin.loggedOut);
      expect(CliSetup.parseStatus(CliAgentKind.gemini, 0, ''), CliLogin.unknown);
      expect(CliSetup.statusArgs(CliAgentKind.gemini), isNull, reason: 'Gemini 没有查状态的命令');
    });

    test('登录命令：路径里有空格和引号也不会断', () {
      expect(
        CliSetup.loginCommandLine(CliAgentKind.claude, '/Users/x/.local/bin/claude'),
        "'/Users/x/.local/bin/claude' auth login",
      );
      expect(
        CliSetup.loginCommandLine(CliAgentKind.codex, "/Users/o'neil/my tools/codex"),
        "'/Users/o'\\''neil/my tools/codex' login",
      );
      expect(CliSetup.loginCommandLine(CliAgentKind.gemini, '/opt/homebrew/bin/gemini'), "'/opt/homebrew/bin/gemini'");
      expect(
        CliSetup.loginCommandLine(CliAgentKind.codex, r'C:\Users\x\AppData\Roaming\npm\codex.cmd', windows: true),
        r"& 'C:\Users\x\AppData\Roaming\npm\codex.cmd' login",
      );
      final script = CliSetup.macLoginScript(CliAgentKind.claude, '/Users/x/.local/bin/claude');
      expect(script, startsWith('#!/bin/zsh\n'));
      expect(script, contains("'/Users/x/.local/bin/claude' auth login"));
      expect(script, contains('登录 Claude 账号'));
    });

    test('真查一次本机的登录状态（没装就跳过）', () async {
      for (final kind in [CliAgentKind.codex, CliAgentKind.claude]) {
        final exe = await CliAgentClient.locate(kind);
        if (exe == null) continue;
        expect(await CliSetup.loginState(kind, exe), isNot(CliLogin.unknown), reason: '${kind.label} 能查出登录状态');
      }
    });
  });

  test('cliEnvironment 补上常见的命令位置（macOS 用冒号，Windows 用分号、认 Path）', () {
    final env = CliAgentClient.cliEnvironment({'HOME': '/Users/x', 'PATH': '/usr/bin:/bin'}, false);
    expect(env['PATH'], startsWith('/usr/bin:/bin:'));
    expect(env['PATH'], contains('/Users/x/.local/bin'));
    expect(env['PATH'], contains('/opt/homebrew/bin'));

    final win = CliAgentClient.cliEnvironment({
      'Path': r'C:\Windows;C:\Windows\System32',
      'APPDATA': r'C:\Users\x\AppData\Roaming',
    }, true);
    expect(win.containsKey('PATH'), isFalse, reason: '不要多出一个 PATH，把原来的 Path 盖掉');
    expect(win['Path'], startsWith(r'C:\Windows;C:\Windows\System32;'));
    expect(win['Path'], contains(r'C:\Users\x\AppData\Roaming\npm'));
    expect(win['Path'], isNot(contains(':/')));
  });

  group('本机命令行：提示词不进命令行参数', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('fake_cli'));
    tearDown(() => dir.delete(recursive: true));

    /// 假的命令行：把参数写进 args.txt，把收到的提示词原样回答。
    Future<String> fakeCli(String name, String body) async {
      final f = File(p.join(dir.path, name));
      await f.writeAsString('#!/bin/sh\nprintf "%s\\n" "\$@" > "${dir.path}/args.txt"\n$body\n');
      await Process.run('chmod', ['+x', f.path]);
      return f.path;
    }

    const messages = [LlmMessage('system', '方法；带"引号" && rm -rf ~'), LlmMessage('user', '内容 \$HOME')];

    test('Claude Code：提示词走标准输入', () async {
      final exe = await fakeCli('claude', 'cat');
      final answer = await CliAgentClient(CliAgentKind.claude, exe).chat(messages);
      expect(answer, contains('方法；带"引号" && rm -rf ~'));
      expect(answer, contains('内容 \$HOME'));
      final args = await File(p.join(dir.path, 'args.txt')).readAsString();
      expect(args, isNot(contains('方法')));
      expect(args, contains('--no-session-persistence'));
    });

    test('Codex：提示词走标准输入（参数最后是 -），回答从 -o 文件读', () async {
      // 假 codex：找到 -o 后面的路径，把标准输入写进去。
      final exe = await fakeCli('codex', r'''
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
cat > "$out"''');
      final answer = await CliAgentClient(CliAgentKind.codex, exe).chat(messages);
      expect(answer, contains('内容 \$HOME'));
      final args = (await File(p.join(dir.path, 'args.txt')).readAsString()).trim().split('\n');
      expect(args.last, '-');
      expect(args, containsAll(['read-only', '--ephemeral']));
      expect(args.join(), isNot(contains('方法')));
    });

    test('Antigravity 的 agy：提示词写进临时文件夹的 prompt.md，-p 放最后', () async {
      final exe = await fakeCli('agy', 'cat prompt.md');
      final answer = await CliAgentClient(CliAgentKind.gemini, exe).chat(messages);
      expect(answer, contains('内容 \$HOME'));
      final args = (await File(p.join(dir.path, 'args.txt')).readAsString()).trim().split('\n');
      expect(args[args.length - 2], '-p');
      expect(args.last, contains('prompt.md'));
      expect(args, contains('--sandbox'));
    });

    test('取消时结束进程，马上返回', () async {
      final exe = await fakeCli('claude', 'sleep 30');
      final cancel = LlmCancelToken();
      final watch = Stopwatch()..start();
      Future<void>.delayed(const Duration(milliseconds: 300), cancel.cancel);
      await expectLater(
        CliAgentClient(CliAgentKind.claude, exe).chat(messages, cancel: cancel),
        throwsA(isA<LlmCancelled>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(CliProcesses.count, 0);
    });
  }, skip: Platform.isWindows ? '用 sh 写的假命令行' : null);
}

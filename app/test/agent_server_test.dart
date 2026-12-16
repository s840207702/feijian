import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feijian/src/agent/agent_args.dart';
import 'package:feijian/src/agent/agent_job.dart';
import 'package:feijian/src/agent/agent_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 假的 AI 工具：发请求、收回复。
class _Client {
  _Client(List<AgentTool> tools, {Duration? wait, AgentProgress Function()? progress}) {
    server = AgentServer(
      tools: tools,
      send: (l) => got.add((jsonDecode(l) as Map).cast<String, Object?>()),
      progress: progress ?? () => (percent: 30, status: '正在导出'),
      version: '9.9.9',
      waitLimit: wait,
    );
  }

  late final AgentServer server;
  final got = <Map<String, Object?>>[];
  var _id = 0;

  Map<String, Object?>? reply(int id) => got.where((m) => m['id'] == id).firstOrNull;

  Future<Map<String, Object?>> ask(String method, [Map<String, Object?>? params]) async {
    final id = ++_id;
    await server.receive(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params}));
    return reply(id)!;
  }

  Future<({String text, bool error})> call(String name, [Map<String, Object?> args = const {}]) async {
    final r = (await ask('tools/call', {'name': name, 'arguments': args}))['result'] as Map;
    return (text: ((r['content'] as List).single as Map)['text'] as String, error: r['isError'] as bool);
  }
}

AgentTool _tool(
  String name,
  Future<AgentResult> Function(AgentArgs a, AgentJob j) run, {
  Map<String, AgentParam> params = const {},
}) => AgentTool(name: name, title: '做$name', about: '', params: params, run: run);

void main() {
  test('打招呼：版本对得上就用对方的，对不上给最新的；能列出工具', () async {
    final c = _Client([_tool('cut', (_, _) async => const AgentResult('好了'))]);
    var r =
        (await c.ask('initialize', {
              'protocolVersion': '2025-06-18',
              'clientInfo': {'name': 'x'},
            }))['result']
            as Map;
    expect(r['protocolVersion'], '2025-06-18');
    expect((r['serverInfo'] as Map)['version'], '9.9.9');
    r = (await c.ask('initialize', {'protocolVersion': '1999-01-01'}))['result'] as Map;
    expect(r['protocolVersion'], AgentServer.protocolVersions.first);
    final tools = ((await c.ask('tools/list'))['result'] as Map)['tools'] as List;
    expect([for (final t in tools) (t as Map)['name']], ['cut', 'wait_job']);
    expect((await c.ask('ping'))['result'], isEmpty);
    expect(((await c.ask('resources/list'))['error'] as Map)['code'], -32601);
  });

  test('不是 JSON、通知、空行都不会让它停下', () async {
    final c = _Client([]);
    await c.server.receive('{乱写');
    expect((c.got.single['error'] as Map)['code'], -32700);
    await c.server.receive('');
    await c.server.receive('{"jsonrpc":"2.0","method":"notifications/initialized"}');
    expect(c.got, hasLength(1));
  });

  test('参数写错：说清楚错在哪，当成没做成', () async {
    final c = _Client([
      _tool(
        'cut',
        (a, _) async => AgentResult('${a.pick('mode')} ${a.number('n')} ${a.flag('on')}'),
        params: {
          'mode': AgentParam.pick(const ['紧凑', 'MP4'], '模式', required: true),
          'n': AgentParam.number('几', min: 1, max: 5),
          'on': AgentParam.flag('开'),
        },
      ),
    ]);
    expect(await c.call('cut', {'mode': 'mp4', 'n': '2', 'on': 'true'}), (text: 'MP4 2.0 true', error: false));
    expect((await c.call('cut')).text, contains('缺参数“mode”'));
    expect((await c.call('cut', {'mode': '紧凑', 'x': 1})).text, contains('没有“x”这个参数'));
    final wrong = await c.call('cut', {'mode': '很紧'});
    expect(wrong.error, isTrue);
    expect(wrong.text, contains('紧凑、MP4'));
    expect((await c.call('cut', {'mode': '紧凑', 'n': 9})).text, contains('最大 5'));
    expect(((await c.ask('tools/call', {'name': '没有'}))['error'] as Map)['code'], -32602);
  });

  test('路径：要完整路径、要存在；输出文件夹没有就新建', () async {
    final dir = await Directory.systemTemp.createTemp('agent_args_');
    addTearDown(() => dir.delete(recursive: true));
    final params = {'paths': AgentParam.paths('', required: true), 'output_dir': AgentParam.text('')};
    expect(AgentArgs(params, {'paths': dir.path}).paths(), [dir.path], reason: '只给一个、没写成列表也认');
    expect(
      () => AgentArgs(params, {
        'paths': ['a.mp4'],
      }).paths(),
      throwsA(isA<AgentProblem>()),
    );
    expect(
      () => AgentArgs(params, {
        'paths': [p.join(dir.path, '没有')],
      }).paths(),
      throwsA(isA<AgentProblem>()),
    );
    final out = p.join(dir.path, '新的', '里面');
    final a = AgentArgs(params, {
      'paths': [dir.path],
      'output_dir': out,
    });
    expect(a.outputDir(() => '/x'), out);
    expect(Directory(out).existsSync(), isTrue);
    expect(
      AgentArgs(params, {
        'paths': [dir.path],
      }).outputDir(() => '/x'),
      '/x',
    );
  });

  test('一次只做一件，后来的排队', () async {
    final gates = [Completer<void>(), Completer<void>()];
    final log = <String>[];
    var n = 0;
    final c = _Client([
      _tool('cut', (_, _) async {
        final i = n++;
        log.add('开始 $i');
        await gates[i].future;
        log.add('做完 $i');
        return AgentResult('$i');
      }),
    ], wait: const Duration(minutes: 1));
    final a = c.call('cut'), b = c.call('cut');
    await pumpEventQueue();
    expect(log, ['开始 0']);
    gates[0].complete();
    expect((await a).text, '0');
    await pumpEventQueue();
    expect(log, ['开始 0', '做完 0', '开始 1']);
    gates[1].complete();
    expect((await b).text, '1');
  });

  test('有活、都干完了各说一声', () async {
    final seen = <bool>[];
    final server = AgentServer(
      tools: [_tool('cut', (_, _) async => const AgentResult('好'))],
      send: (_) {},
      progress: () => (percent: 0, status: ''),
      onBusy: seen.add,
    );
    String ask(int id) => '{"jsonrpc":"2.0","id":$id,"method":"tools/call","params":{"name":"cut"}}';
    await Future.wait([server.receive(ask(1)), server.receive(ask(2))]);
    await pumpEventQueue();
    expect(seen, [true, false]);
  });

  test('等太久先回“还在做”，再用编号接着等；Claude Code 一直等到做完', () async {
    final gate = Completer<void>();
    final tool = _tool('cut', (_, _) async {
      await gate.future;
      return const AgentResult('切好了', outputs: ['/a.mp4']);
    });
    final c = _Client([tool], wait: const Duration(milliseconds: 30));
    final first = await c.call('cut');
    expect(first.error, isFalse);
    expect(first.text, allOf(contains('还在做：做cut · 30% · 正在导出'), contains('j1')));
    expect((await c.call('wait_job', {'job': 'j1'})).text, contains('还在做'));
    gate.complete();
    expect((await c.call('wait_job', {'job': 'j1'})).text, '切好了\n成品：\n- /a.mp4');
    expect((await c.call('wait_job', {'job': 'j1'})).error, isTrue, reason: '结果取走了');
  });

  test('点停止：活跟着停，不再回复', () async {
    var stopped = false;
    final c = _Client([
      _tool('cut', (_, j) async {
        final gate = Completer<void>();
        j.onCancel(() {
          stopped = true;
          gate.complete();
        });
        await gate.future;
        throw const AgentProblem('已停下');
      }),
    ], wait: const Duration(minutes: 1));
    final pending = c.server.receive('{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"cut"}}');
    await pumpEventQueue();
    await c.server.receive('{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"a"}}');
    await pending;
    expect(stopped, isTrue);
    expect(c.got, isEmpty);
    // 停过之后还能接着用。
    expect((await c.ask('ping'))['result'], isEmpty);
  });

  test('要进度的：只增不减，带上一句话', () async {
    final gate = Completer<void>();
    var percent = 10;
    final c = _Client(
      [
        _tool('cut', (_, _) async {
          await gate.future;
          return const AgentResult('好');
        }),
      ],
      wait: const Duration(minutes: 1),
      progress: () => (percent: percent, status: '正在导出'),
    );
    final pending = c.ask('tools/call', {
      'name': 'cut',
      '_meta': {'progressToken': 7},
    });
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    percent = 5;
    await Future<void>.delayed(const Duration(seconds: 1));
    gate.complete();
    await pending;
    final seen = [
      for (final m in c.got)
        if (m['method'] == 'notifications/progress') m['params'] as Map,
    ];
    expect(seen.single, {'progressToken': 7, 'progress': 10, 'total': 100, 'message': '做cut · 10% · 正在导出'});
  });

  test('那边退出：没做完的都停下', () async {
    var stopped = false;
    final c = _Client([
      _tool('cut', (_, j) async {
        final gate = Completer<void>();
        j.onCancel(gate.complete);
        await gate.future;
        stopped = true;
        return const AgentResult('');
      }),
    ], wait: const Duration(milliseconds: 10));
    await c.call('cut');
    await c.server.close();
    expect(stopped, isTrue);
  });

  test('结果写成文字：成品多时只列一部分、写相对路径；全没做成算出错', () {
    final many = AgentResult('切出 50 段。', outputs: [for (var i = 0; i < 50; i++) '/out/a/$i.mp4'], folder: '/out/a');
    final lines = many.text.split('\n');
    expect(lines[1], '成品文件夹：/out/a');
    expect(lines[2], '成品（只列前 40 个，一共 50 个）：');
    expect(lines[3], '- 0.mp4');
    expect(lines, hasLength(43));
    const bad = AgentResult('做好 0 个。', failed: [('a.mp4', '读不了')]);
    expect(bad.isError, isTrue);
    expect(bad.text, '做好 0 个。\n没做成：\n- a.mp4：读不了');
    expect(bad.toJson()['ok'], isFalse);
  });
}

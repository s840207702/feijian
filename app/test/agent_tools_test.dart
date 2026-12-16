import 'dart:convert';
import 'dart:io';

import 'package:feijian/src/agent/agent_main.dart';
import 'package:feijian/src/agent/agent_presence.dart';
import 'package:feijian/src/agent/agent_tools.dart';
import 'package:feijian/src/modules.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory home;

  setUp(() async => home = await Directory.systemTemp.createTemp('agent_tools_'));
  tearDown(() => home.delete(recursive: true));

  test('每个页都有工具，名字各家 AI 都认；参数表能写成 JSON', () {
    final tools = AgentTools(() => throw StateError('不该启动')).all;
    final titles = tools.map((t) => t.title).join(' ');
    for (final m in modules) {
      expect(titles, contains(m.name), reason: '${m.name} 没有工具');
    }
    expect(tools.map((t) => t.name).toSet(), hasLength(tools.length));
    for (final t in tools) {
      expect(t.name, matches(RegExp(r'^[a-z_]{1,40}$')));
      final j = jsonDecode(jsonEncode(t.toJson())) as Map;
      expect((j['inputSchema'] as Map)['type'], 'object');
    }
  });

  test('只有这三个参数才算 AI 调用', () {
    expect(isAgentLaunch(['--mcp']), isTrue);
    expect(isAgentLaunch(['--call', 'convert']), isTrue);
    expect(isAgentLaunch(const []), isFalse);
    expect(isAgentLaunch(['-NSDocumentRevisionsDebugMode', 'YES']), isFalse);
  });

  test('更新前只请走闲着的；在干活的、别的程序都不动', () async {
    final dir = p.join(home.path, 'agents');
    for (final (id, busy) in [(11, false), (12, true), (13, false)]) {
      AgentPresence(folder: dir, process: id).mark(busy: busy);
    }
    final killed = <int>[];
    await AgentPresence.dismissIdle(
      folder: dir,
      isOurs: (id) async => id != 13,
      kill: (id) {
        killed.add(id);
        return true;
      },
    );
    expect(killed, [11]);
    expect([for (final f in Directory(dir).listSync()) p.basename(f.path)], ['12']);
    AgentPresence(folder: dir, process: 12).leave();
    expect(Directory(dir).listSync(), isEmpty);
    await AgentPresence.dismissIdle(folder: p.join(home.path, '没有'));
  });
}

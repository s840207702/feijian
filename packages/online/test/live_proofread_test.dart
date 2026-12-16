@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:test/test.dart';

/// 用本机命令行助手真跑一次 AI 校对，默认跳过。
///
/// 运行：FEIJIAN_LIVE_CLI=claude FEIJIAN_LIVE_TRANSCRIPT=…/transcript.json [FEIJIAN_LIVE_SCRIPT=…/口播稿.md]
///   dart test test/live_proofread_test.dart
void main() {
  final env = Platform.environment;
  final cli = CliAgentKind.values.where((k) => k.command == env['FEIJIAN_LIVE_CLI']).firstOrNull;
  final file = env['FEIJIAN_LIVE_TRANSCRIPT'];

  test(
    'AI 校对一份真实的逐字稿',
    () async {
      final t = Transcript.fromJson(jsonDecode(File(file!).readAsStringSync()))!;
      final script = env['FEIJIAN_LIVE_SCRIPT'] == null
          ? null
          : cleanScript(File(env['FEIJIAN_LIVE_SCRIPT']!).readAsStringSync());
      final exe = await CliAgentClient.locate(cli!);
      expect(exe, isNotNull);
      final sw = Stopwatch()..start();
      final r = await aiProofread(
        CliAgentClient(cli, exe!),
        t,
        script: script,
        terms: (env['FEIJIAN_LIVE_TERMS'] ?? '').split(',').where((s) => s.isNotEmpty).toList(),
      );
      // ignore: avoid_print
      print('${t.lines.length} 句，用了 ${sw.elapsed.inSeconds} 秒；采用 ${r.applied.length} 处，没采用 ${r.rejected.length} 处');
      for (final f in r.applied) {
        // ignore: avoid_print
        print('  ${clock(f.time)}  ${f.from} → ${f.to}');
      }
      for (final x in r.rejected) {
        // ignore: avoid_print
        print('  ✗ ${x.fix}（${x.reason}）');
      }
      if (env['FEIJIAN_LIVE_OUT'] case final out?)
        File(out).writeAsStringSync(r.transcript.lines.map((l) => l.text).join('\n'));
      expect(r.transcript.lines.length, t.lines.length);
    },
    skip: cli == null || file == null ? '设置 FEIJIAN_LIVE_CLI 和 FEIJIAN_LIVE_TRANSCRIPT 才运行' : null,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}

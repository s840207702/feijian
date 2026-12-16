import 'dart:async';
import 'dart:io';

import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 测试环境默认把所有 HTTP 请求都换成 400；这里要连本机的测试服务器。
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer server;
  late Future<void> Function(HttpRequest) handle;

  // 只连本机的测试服务器；公开地址一律走一个不存在的代理，马上失败，测试不会真去下载。
  HttpClient offline() => HttpClient()..findProxy = (uri) => uri.host == '127.0.0.1' ? 'DIRECT' : 'PROXY 127.0.0.1:1';

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('feijian_asr_models');
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((r) => handle(r));
  });

  tearDown(() async {
    await server.close(force: true);
    await tmp.delete(recursive: true);
  });

  AsrModels models() => AsrModels(
    root: p.join(tmp.path, 'asr'),
    httpClient: offline,
    mirrors: ['http://127.0.0.1:${server.port}/asr-v1/'],
  );

  test('随包的断句模型装到模型目录；文件大小都对才算下好', () async {
    final m = models();
    expect(m.ready, isFalse);
    await m.installBundled();
    expect(File(m.vadModel).lengthSync(), greaterThan(100000));
    expect(m.ready, isFalse);
    for (final (path, size) in [
      (m.paraformerModel, 243371218),
      (m.paraformerTokens, 75756),
      (m.punctModel, 294372519), // 原版标点模型也认
      (m.punctTokens, 4207480),
    ]) {
      File(path).parent.createSync(recursive: true);
      File(path).openSync(mode: FileMode.write)
        ..truncateSync(size)
        ..closeSync();
    }
    expect(m.ready, isTrue);
    File(m.punctTokens).writeAsStringSync('坏');
    expect(m.ready, isFalse, reason: '大小不对要重下');
  });

  test('下载内容对不上校验值时不用它，说明每个地址的原因，不留半截文件', () async {
    final asked = <String>[];
    handle = (r) async {
      asked.add(r.uri.path);
      r.response.add(List.filled(1000, 7));
      await r.response.close();
    };
    final progress = <int>[];
    await expectLater(
      models().download(onProgress: (got, _) => progress.add(got)),
      throwsA(
        isA<AsrDownloadException>()
            .having((e) => e.message, 'message', contains('127.0.0.1：文件校验没通过'))
            .having((e) => e.message, 'message', contains('github.com：'))
            .having((e) => e.message, 'message', contains('modelscope.cn：连不上')),
      ),
    );
    expect(asked, contains('/asr-v1/paraformer/model.int8.onnx'));
    expect(asked, contains('/asr-v1/punct/tokens.json'));
    expect(progress, isNotEmpty);
    final left = Directory(p.join(tmp.path, 'asr')).listSync(recursive: true).map((e) => p.basename(e.path));
    expect(left.where((n) => n.endsWith('.part') || n.startsWith('download_')), isEmpty);
  });

  test('取消下载：服务器不再发数据时也马上停', () async {
    final started = Completer<void>();
    handle = (r) async {
      r.response.contentLength = 243371218;
      r.response.add(List.filled(4096, 1));
      await r.response.flush();
      if (!started.isCompleted) started.complete();
      // 之后一直不发
    };
    var cancel = false;
    final f = models().download(cancel: () => cancel);
    await started.future;
    final sw = Stopwatch()..start();
    cancel = true;
    await expectLater(f, throwsA(isA<AsrDownloadCancelled>()));
    expect(sw.elapsedMilliseconds, lessThan(2000));
    expect(File(p.join(tmp.path, 'asr', 'paraformer', 'model.int8.onnx.part')).existsSync(), isFalse);
  });

  test('没有自己的地址时先去魔搭，再试别处', () async {
    final hosts = <String>[];
    final m = AsrModels(
      root: p.join(tmp.path, 'asr'),
      httpClient: () => HttpClient()
        ..findProxy = (uri) {
          hosts.add(uri.host);
          return 'PROXY 127.0.0.1:1';
        },
    );
    await expectLater(m.download(), throwsA(isA<AsrDownloadException>()));
    // 标点的两个文件各试魔搭两家，再去 GitHub 拿压缩包，最后是魔搭上的原版。
    expect(hosts, [for (var i = 0; i < 4; i++) 'modelscope.cn', 'github.com', 'modelscope.cn']);
  });

  // 真的下载一遍（约 300MB），确认公开地址和校验值都还对。默认跳过：
  // FEIJIAN_LIVE=1 FEIJIAN_ASR_MODELS=/path/to/models/asr-v1 flutter test test/asr_models_test.dart
  test(
    '联网：公开地址能下载，校验通过',
    () async {
      final m = AsrModels(root: Platform.environment['FEIJIAN_ASR_MODELS'] ?? p.join(tmp.path, 'live'));
      var last = 0;
      await m.download(
        onProgress: (got, total) {
          if (got - last > 50 * 1024 * 1024) {
            last = got;
            // ignore: avoid_print
            print('已下载 ${got ~/ 1024 ~/ 1024}MB / ${total ~/ 1024 ~/ 1024}MB');
          }
        },
      );
      expect(m.ready, isTrue);
      expect(File(m.punctModel).lengthSync(), 75519198, reason: '应该拿到 int8 版标点模型');
    },
    skip: Platform.environment['FEIJIAN_LIVE'] == '1' ? null : '设置 FEIJIAN_LIVE=1 才运行联网测试',
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

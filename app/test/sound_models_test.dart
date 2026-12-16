import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:feijian/src/services/model_fetch.dart';
import 'package:feijian/src/services/sound/sound_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 觅音的模型下载：按顺序试地址、核对校验值、能取消、不留半截文件。连的是本机的测试服务器。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 测试环境默认把所有 HTTP 请求都换成 400；这里要连本机的测试服务器。
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer server;
  late Future<void> Function(HttpRequest) handle;
  final good = List.generate(5000, (i) => i % 251);

  // 只连本机的测试服务器；公开地址一律走一个不存在的代理，马上失败。
  HttpClient offline() => HttpClient()..findProxy = (uri) => uri.host == '127.0.0.1' ? 'DIRECT' : 'PROXY 127.0.0.1:1';

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('feijian_sound_models');
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((r) => handle(r));
  });

  tearDown(() async {
    await server.close(force: true);
    await tmp.delete(recursive: true);
  });

  SoundModels models() => SoundModels(
    root: p.join(tmp.path, 'sound'),
    httpClient: offline,
    mirrors: ['http://127.0.0.1:${server.port}/sound-v1/'],
    denoiseFile: SoundModelFile(
      'denoise/model.onnx',
      sizes: {good.length: '${sha256.convert(good)}'},
      urls: const ['https://example.invalid/model.onnx'],
    ),
  );

  test('下载：从镜像下到模型目录，报进度，下好后不再下', () async {
    final asked = <String>[];
    handle = (r) async {
      asked.add(r.uri.path);
      r.response.add(good);
      await r.response.close();
    };
    final m = models();
    expect(m.denoiseReady, isFalse);
    final progress = <(int, int)>[];
    await m.downloadDenoise(onProgress: (got, total) => progress.add((got, total)));
    expect(m.denoiseReady, isTrue);
    expect(File(m.denoiseModel).readAsBytesSync(), good);
    expect(asked, ['/sound-v1/denoise/model.onnx']);
    expect(progress.last, (5000, 5000));
    await m.downloadDenoise();
    expect(asked.length, 1);
  });

  test('内容对不上校验值时不用它，说明每个地址的原因，不留半截文件', () async {
    handle = (r) async {
      r.response.add(List.filled(5000, 7));
      await r.response.close();
    };
    final m = models();
    await expectLater(
      m.downloadDenoise(),
      throwsA(
        isA<AsrDownloadException>()
            .having((e) => e.message, 'message', startsWith('降噪模型下载失败'))
            .having((e) => e.message, 'message', contains('127.0.0.1：文件校验没通过'))
            .having((e) => e.message, 'message', contains('example.invalid：')),
      ),
    );
    expect(m.denoiseReady, isFalse);
    expect(Directory(p.dirname(m.denoiseModel)).listSync(), isEmpty);
  });

  test('下到一半取消：服务器不再发数据时也马上停，不留半截文件', () async {
    final started = Completer<void>();
    handle = (r) async {
      r.response.contentLength = good.length;
      r.response.add(good.sublist(0, 4096));
      await r.response.flush();
      if (!started.isCompleted) started.complete();
      // 之后一直不发
    };
    final m = models();
    var cancel = false;
    final f = m.downloadDenoise(cancel: () => cancel);
    await started.future;
    final sw = Stopwatch()..start();
    cancel = true;
    await expectLater(f, throwsA(isA<AsrDownloadCancelled>()));
    expect(sw.elapsedMilliseconds, lessThan(2000));
    expect(Directory(p.dirname(m.denoiseModel)).listSync(), isEmpty);
  });

  group('人声分离模型', () {
    // 原版（没带说明信息）和转好的版本（原版 + 说明信息）。
    final bare = List.generate(3000, (i) => i % 199);
    const meta = [('model_type', 'UVR'), ('n_fft', '6144')];
    final full = [...bare, ...onnxMetadata(meta)];

    SoundModels one({List<String> urls = const []}) => SoundModels(
      root: p.join(tmp.path, 'sound'),
      httpClient: offline,
      mirrors: ['http://127.0.0.1:${server.port}/sound-v1/'],
      separateFile: SoundModelFile(
        'separate/model.onnx',
        sizes: {full.length: '${sha256.convert(full)}'},
        bare: (size: bare.length, sha256: '${sha256.convert(bare)}', metadata: meta),
        urls: urls,
      ),
    );

    test('下到转好的版本：直接用', () async {
      handle = (r) async {
        r.response.add(full);
        await r.response.close();
      };
      final m = one();
      expect(m.separateReady, isFalse);
      final progress = <(int, int)>[];
      await m.downloadSeparate(onProgress: (got, total) => progress.add((got, total)));
      expect(m.separateReady, isTrue);
      expect(File(m.separateModel).readAsBytesSync(), full);
      expect(progress.last, (full.length, full.length));
    });

    test('下到原版：补上说明信息，和转好的版本一模一样', () async {
      handle = (r) async {
        r.response.add(bare);
        await r.response.close();
      };
      final m = one();
      final progress = <(int, int)>[];
      await m.downloadSeparate(onProgress: (got, total) => progress.add((got, total)));
      expect(m.separateReady, isTrue);
      expect(File(m.separateModel).readAsBytesSync(), full);
      expect(progress.last, (full.length, full.length));
      expect(progress.every((e) => e.$1 <= e.$2), isTrue);
      expect(Directory(p.dirname(m.separateModel)).listSync().map((e) => p.basename(e.path)), ['model.onnx']);
    });

    test('只有原版、没补说明信息的文件不算下好', () async {
      final m = one();
      File(m.separateModel)
        ..createSync(recursive: true)
        ..writeAsBytesSync(bare);
      expect(m.separateReady, isFalse);
    });

    test('大小和原版一样但内容不对：不补、不留，换下一个地址', () async {
      final asked = <String>[];
      handle = (r) async {
        asked.add(r.uri.path);
        r.response.add(r.uri.path.startsWith('/second') ? bare : List.filled(bare.length, 7));
        await r.response.close();
      };
      final m = one(urls: ['http://127.0.0.1:${server.port}/second/model.onnx']);
      await m.downloadSeparate();
      expect(asked, ['/sound-v1/separate/model.onnx', '/second/model.onnx']);
      expect(File(m.separateModel).readAsBytesSync(), full);
    });

    test('都下不了：说明原因，不留文件', () async {
      handle = (r) async {
        if (r.uri.path.startsWith('/second')) {
          r.response.add(List.filled(bare.length, 7));
        } else {
          r.response.statusCode = 404;
        }
        await r.response.close();
      };
      final m = one(urls: ['http://127.0.0.1:${server.port}/second/model.onnx']);
      await expectLater(
        m.downloadSeparate(),
        throwsA(
          isA<AsrDownloadException>()
              .having((e) => e.message, 'message', startsWith('人声分离模型下载失败'))
              .having((e) => e.message, 'message', contains('127.0.0.1：HTTP 404'))
              .having((e) => e.message, 'message', contains('127.0.0.1：文件校验没通过')),
        ),
      );
      expect(m.separateReady, isFalse);
      expect(Directory(p.dirname(m.separateModel)).listSync(), isEmpty);
    });

    test('正式的模型约 64MB；补的说明信息和 sherpa-onnx 转好的版本末尾那段逐字节一样', () {
      final f = SoundModels.vocFt;
      expect(SoundModels.separateBytes, 66762795);
      // 2026-12-12 从 sherpa-onnx 发布的 UVR-MDX-NET-Voc_FT.onnx 末尾取的 305 个字节。
      const tail =
          'chEKCm1vZGVsX3R5cGUSA1VWUnIgCgptb2RlbF9uYW1lEhJVVlItTURYLU5FVC1Wb2NfRlRyFAoLc2FtcGxlX3JhdGUSBTQ0MTAwclYKB2NvbW1l'
          'bnQSS1RoaXMgbW9kZWwgaXMgZG93bmxvYWRlZCBmcm9tIGh0dHBzOi8vZ2l0aHViLmNvbS9UUnZsdnIvbW9kZWxfcmVwby9yZWxlYXNlc3INCgVu'
          'X2ZmdBIENjE0NHILCgZjZW50ZXISATFyEwoLd2luZG93X3R5cGUSBGhhbm5yEgoKd2luX2xlbmd0aBIENjE0NHISCgpob3BfbGVuZ3RoEgQxMDI0'
          'cgwKBWRpbV90EgMyNTZyDQoFZGltX2YSBDMwNzJyCgoFZGltX2MSATRyCgoFc3RlbXMSATI=';
      expect(base64.encode(onnxMetadata(f.bare!.metadata)), tail);
      expect(f.sizes.keys.single - f.bare!.size, base64.decode(tail).length);
    });

    test('说明信息太长时报错，不写出坏文件', () {
      expect(() => onnxMetadata([('k', 'v' * 200)]), throwsArgumentError);
    });
  });

  test('正式的降噪模型约 10MB', () {
    expect(SoundModels.denoiseBytes, inInclusiveRange(10 * 1000 * 1000, 11 * 1000 * 1000));
  });
}

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// 下载模型文件的公共部分（识别模型、声音模型共用）：边下边算 SHA-256、能随时取消。

/// 下载 [url] 到 [path]，返回文件的 SHA-256。[report] 收到已下载的字节数。
/// [cancel] 返回 true 时马上停（不等下一块数据到）并抛出 [AsrDownloadCancelled]。
Future<String> fetchWithSha256(
  String url,
  String path, {
  void Function(int received)? report,
  bool Function()? cancel,
  HttpClient Function()? httpClient,
}) async {
  if (cancel?.call() ?? false) throw const AsrDownloadCancelled();
  final client = (httpClient ?? HttpClient.new)()..connectionTimeout = const Duration(seconds: 20);
  final done = Completer<String>();
  Timer? watch;
  watch = Timer.periodic(const Duration(milliseconds: 200), (_) {
    if ((cancel?.call() ?? false) && !done.isCompleted) {
      client.close(force: true);
      done.completeError(const AsrDownloadCancelled());
    }
  });
  final transfer =
      () async {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set(HttpHeaders.userAgentHeader, 'feijian');
        final res = await req.close().timeout(const Duration(seconds: 30));
        if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
        final sink = File(path).openWrite();
        final hash = AccumulatorSink<Digest>();
        final hasher = sha256.startChunkedConversion(hash);
        var got = 0;
        try {
          await for (final chunk in res.timeout(const Duration(seconds: 60))) {
            if (done.isCompleted) return;
            sink.add(chunk);
            hasher.add(chunk);
            got += chunk.length;
            report?.call(got);
          }
        } finally {
          await sink.close();
        }
        hasher.close();
        if (!done.isCompleted) done.complete(hash.events.single.toString());
      }().then(
        (_) {},
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
      );
  try {
    return await done.future;
  } finally {
    watch.cancel();
    client.close(force: true);
    // 等文件真的关上再返回：调用方接着要删半截文件或改名，Windows 上文件还开着就删不掉、改不了。
    await transfer.timeout(const Duration(seconds: 5), onTimeout: () {});
  }
}

/// 下载失败的原因，一句话。
String shortDownloadError(Object e) {
  if (e is TimeoutException) return '连接超时';
  if (e is SocketException) return '连不上';
  if (e is HttpException) return e.message;
  return '$e';
}

class AsrDownloadCancelled implements Exception {
  const AsrDownloadCancelled();

  @override
  String toString() => '已取消下载';
}

class AsrDownloadException implements Exception {
  const AsrDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// crypto 包的分块哈希需要一个收结果的 Sink。
class AccumulatorSink<T> implements Sink<T> {
  final events = <T>[];

  @override
  void add(T event) => events.add(event);

  @override
  void close() {}
}

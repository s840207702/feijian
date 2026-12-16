import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

/// 对一段原始声音数据做处理（降噪、以后的人声分离）。界面层只认这个接口，测试里可以换成假的。
abstract interface class PcmDenoiser {
  /// [input] 是 48kHz、32 位浮点、[channels] 个声道交错的原始数据，处理后写到 [output]，格式不变、长度不变。
  /// [onProgress] 收到 0~1；[isCancelled] 返回 true 时尽快停下并抛出 [SoundCancelled]。
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  });
}

class SoundCancelled implements Exception {
  const SoundCancelled();

  @override
  String toString() => '已取消';
}

class SoundException implements Exception {
  const SoundException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 用 sherpa-onnx 的降噪（DPDFNet）处理。每个声道一条单独的线程同时跑（双声道比排队快近一倍），界面不卡。
///
/// 一秒一秒地喂（流式），内存不随文件变长；每个声道各用一个降噪器（它带着前面声音的记忆，不能两个声道混用）。
/// 模型会让声音晚出来 40 毫秒（它要先听一点后面的），这里把开头晚的那段丢掉、末尾补推出来，处理后和原来逐个采样对齐，
/// 放回视频不会音画不同步。
class SherpaDenoiser implements PcmDenoiser {
  const SherpaDenoiser({required this.model, this.threads = 2});

  /// 模型文件的路径。
  final String model;

  /// 每个声道的降噪器用几条线程算。
  final int threads;

  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final ch = channels;
    final workers = <_Channel>[];
    RandomAccessFile? reader;
    IOSink? sink;
    void check() {
      if (isCancelled?.call() ?? false) throw const SoundCancelled();
    }

    try {
      for (var c = 0; c < ch; c++) {
        workers.add(await _Channel.spawn(model, threads));
        check();
      }
      final file = File(input);
      final totalFrames = file.lengthSync() ~/ (4 * ch);
      reader = await file.open();
      sink = File(output).openWrite();

      // 每个声道已经出来、还没写出去的采样；开头晚出来的那段丢掉（见 [_delay]）。
      final pending = [for (var c = 0; c < ch; c++) <Float32List>[]];
      final have = List.filled(ch, 0);
      final skip = List.filled(ch, _delay);
      var written = 0;

      void take(int c, Float32List samples) {
        var s = samples;
        if (skip[c] > 0) {
          final drop = skip[c] < s.length ? skip[c] : s.length;
          skip[c] -= drop;
          s = Float32List.sublistView(s, drop);
        }
        if (s.isEmpty) return;
        pending[c].add(s);
        have[c] += s.length;
      }

      /// 把各声道都有的那部分交错着写出去；[last] 时写到和原来一样长，不够的补静音。
      void flushOut({bool last = false}) {
        var n = have.reduce((a, b) => a < b ? a : b);
        if (written + n > totalFrames || last) n = totalFrames - written;
        if (n <= 0) return;
        final block = Float32List(n * ch);
        for (var c = 0; c < ch; c++) {
          var filled = 0;
          while (filled < n && pending[c].isNotEmpty) {
            final head = pending[c].first;
            final count = head.length <= n - filled ? head.length : n - filled;
            for (var i = 0; i < count; i++) {
              block[(filled + i) * ch + c] = head[i];
            }
            filled += count;
            if (count == head.length) {
              pending[c].removeAt(0);
            } else {
              pending[c][0] = Float32List.sublistView(head, count);
            }
          }
          have[c] -= filled;
        }
        sink!.add(block.buffer.asUint8List(0, n * ch * 4));
        written += n;
      }

      var readFrames = 0;
      while (readFrames < totalFrames) {
        check();
        final n = totalFrames - readFrames < _chunk ? totalFrames - readFrames : _chunk;
        final bytes = await reader.read(n * ch * 4);
        final frames = bytes.length ~/ (4 * ch);
        if (frames == 0) break;
        // 读出来的字节不一定按 4 对齐，拷一份再当浮点数看。
        final data = Float32List.view(Uint8List.fromList(bytes).buffer, 0, frames * ch);
        final results = await Future.wait([
          for (var c = 0; c < ch; c++)
            workers[c].run(() {
              if (ch == 1) return data;
              final mono = Float32List(frames);
              for (var i = 0; i < frames; i++) {
                mono[i] = data[i * ch + c];
              }
              return mono;
            }()),
        ]);
        for (var c = 0; c < ch; c++) {
          take(c, results[c]);
        }
        readFrames += frames;
        flushOut();
        // 写得比磁盘快时等一等，免得声音数据都堆在内存里。
        await sink.flush();
        onProgress?.call(totalFrames == 0 ? 1 : readFrames / totalFrames);
      }
      check();
      // 末尾补一段静音，把还压在模型里的最后一小段推出来。
      final tails = await Future.wait([for (final w in workers) w.finish()]);
      for (var c = 0; c < ch; c++) {
        take(c, tails[c]);
      }
      flushOut(last: true);
      await sink.flush();
      await sink.close();
      sink = null;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      await reader?.close();
      for (final w in workers) {
        w.kill();
      }
    }
  }
}

const _sampleRate = 48000;

/// 每次喂给模型多少个采样（每个声道）：1 秒。
const _chunk = _sampleRate;

/// 流式降噪出来的声音比进去的晚这么多个采样（40 毫秒），总长度不变——也就是开头多 40 毫秒、末尾少 40 毫秒。
/// 2026-12-11 用 30 秒口播实测（和原声做互相关）：DPDFNet 48kHz 版固定是 1920。换模型要重新量。
const _delay = 1920;

/// 一个声道的降噪线程。
class _Channel {
  _Channel._(this._isolate, this._port, this._events);

  final Isolate _isolate;
  final ReceivePort _port;
  final StreamIterator<Object?> _events;
  late final SendPort _send;

  static Future<_Channel> spawn(String model, int threads) async {
    final port = ReceivePort();
    final isolate = await Isolate.spawn(
      _channelWorker,
      (model, threads, port.sendPort),
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final channel = _Channel._(isolate, port, StreamIterator(port));
    try {
      switch (await channel._next()) {
        case ('ready', final SendPort send, final int rate):
          if (rate != _sampleRate) throw SoundException('降噪模型的采样率是 $rate，不是 $_sampleRate');
          channel._send = send;
        case final other:
          throw SoundException('降噪模型加载失败：$other');
      }
    } catch (_) {
      channel.kill();
      rethrow;
    }
    return channel;
  }

  /// 线程发来的下一条消息；出错、意外退出时抛出。
  Future<Object?> _next() async {
    if (!await _events.moveNext()) throw const SoundException('降噪程序意外退出');
    switch (_events.current) {
      case ('error', final String e):
        throw SoundException(e);
      case [final Object e, _]: // 线程里没接住的异常
        throw SoundException('$e');
      case null: // 线程退出了但没给结果（比如原生库崩了）
        throw const SoundException('降噪程序意外退出');
      case final msg:
        return msg;
    }
  }

  Future<Float32List> _samples() async => switch (await _next()) {
    ('ok', final Float32List samples) => samples,
    final other => throw SoundException('降噪程序返回了看不懂的结果：$other'),
  };

  /// 处理一段，返回这次出来的声音（比进去的晚一点，见 [_delay]）。
  Future<Float32List> run(Float32List samples) {
    _send.send(samples);
    return _samples();
  }

  /// 收尾：返回还压在模型里的最后一段。
  Future<Float32List> finish() {
    _send.send('finish');
    return _samples();
  }

  void kill() {
    _isolate.kill(priority: Isolate.immediate);
    _port.close();
  }
}

Future<void> _channelWorker((String, int, SendPort) args) async {
  final (model, threads, out) = args;
  so.OnlineSpeechDenoiser? denoiser;
  final inbox = ReceivePort();
  try {
    so.initBindings();
    denoiser = so.OnlineSpeechDenoiser(
      so.OnlineSpeechDenoiserConfig(
        model: so.OfflineSpeechDenoiserModelConfig(
          dpdfnet: so.OfflineSpeechDenoiserDpdfNetModelConfig(model: model),
          numThreads: threads,
          debug: false,
        ),
      ),
    );
    out.send(('ready', inbox.sendPort, denoiser.sampleRate));
    await for (final msg in inbox) {
      if (msg is Float32List) {
        out.send(('ok', denoiser.run(samples: msg, sampleRate: _sampleRate).samples));
      } else {
        final pushed = denoiser.run(samples: Float32List(_delay), sampleRate: _sampleRate).samples;
        final rest = denoiser.flush().samples;
        out.send((
          'ok',
          Float32List(pushed.length + rest.length)
            ..setAll(0, pushed)
            ..setAll(pushed.length, rest),
        ));
        break;
      }
    }
  } catch (e) {
    out.send(('error', '$e'));
  } finally {
    inbox.close();
    denoiser?.free();
  }
}

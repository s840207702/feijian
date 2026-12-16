import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'denoiser.dart' show SoundCancelled, SoundException;

/// 把一段声音分成人声和伴奏。界面层只认这个接口，测试里可以换成假的。
abstract interface class PcmSeparator {
  /// [input] 是 44.1kHz、32 位浮点、双声道交错的原始数据；人声写到 [vocals]，伴奏写到 [music]，格式、长度和 [input] 一样。
  /// [onProgress] 收到 0~1；[isCancelled] 返回 true 时尽快停下并抛出 [SoundCancelled]。
  Future<void> separate({
    required String input,
    required String vocals,
    required String music,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  });
}

/// 用 sherpa-onnx 跑 UVR 的 MDX-Net 人声模型，在单独的线程里跑，界面不卡。
///
/// sherpa_onnx 的 Dart 包（2.0.4）没有包人声分离，这里直接调它原生库的 C 接口（结构体照 c-api.h 抄，见文件末尾）。
///
/// 一小段一小段交给模型（每段约 5.5 秒），原因有三个（2026-12-12 实测，Voc_FT 模型）：
/// * 快：整段交给它时它会把十几块攒成一批算，比一次只算一块慢 3 倍（Python 里同样 8 个线程：2.1 倍速对 6.7 倍速）。
/// * 有进度、能随时停：原生库这个接口算完才返回，中间停不下来。
/// * 内存不随文件变长。
///
/// 每段前后各多带 4096 个采样（模型自己切块时两边留的是 3072），处理完丢掉；相邻两段在接缝前后各 1024 个采样里
/// 一段渐出、一段渐入。实测和整段处理音质一样（对干净人声的相似度 15.55 / 15.57 dB），接缝处量不出跳变。
/// 文件的开头和结尾垫的是静音。
class SherpaSeparator implements PcmSeparator {
  /// [threads] 不给时用“核数 − 2”个（留两个核给界面和别的程序），最少 2 个、最多 12 个。
  /// App 里实测（M5 Pro，18 核）2 / 4 / 8 / 12 个线程是 1.4 / 2.3 / 4.0 / 5.3 倍速。
  const SherpaSeparator({required this.model, this.threads});

  final String model;
  final int? threads;

  @override
  Future<void> separate({
    required String input,
    required String vocals,
    required String music,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final port = ReceivePort();
    final done = Completer<void>();
    final isolate = await Isolate.spawn(
      _worker,
      (
        _Job(
          input: input,
          vocals: vocals,
          music: music,
          model: model,
          threads: threads ?? (Platform.numberOfProcessors - 2).clamp(2, 12),
        ),
        port.sendPort,
      ),
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final watch = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if ((isCancelled?.call() ?? false) && !done.isCompleted) {
        isolate.kill(priority: Isolate.immediate);
        done.completeError(const SoundCancelled());
      }
    });
    port.listen((msg) {
      if (done.isCompleted) return;
      switch (msg) {
        case ('progress', final double v):
          onProgress?.call(v);
        case 'done':
          done.complete();
        case ('error', final String e):
          done.completeError(SoundException(e));
        case [final Object e, _]: // 线程里没接住的异常
          done.completeError(SoundException('$e'));
        case null: // 线程退出了但没给结果（比如原生库崩了）
          done.completeError(const SoundException('人声分离程序意外退出'));
      }
    });
    try {
      await done.future;
    } finally {
      watch.cancel();
      port.close();
      isolate.kill();
    }
  }
}

class _Job {
  const _Job({
    required this.input,
    required this.vocals,
    required this.music,
    required this.model,
    required this.threads,
  });

  final String input;
  final String vocals;
  final String music;
  final String model;
  final int threads;
}

const _sampleRate = 44100;

/// 每次交给模型多少个采样：247 × 1024。模型一块能出 254976 个（1024 × 255 − 6144），再多一个采样它就要算两块，
/// 所以取略小的整数——每次刚好算一块，不浪费。
const _call = 252928;

/// 每段前后各多带多少（处理完丢掉）。
const _context = 4096;

/// 每段真正留下多少：约 5.55 秒。
const _keep = _call - 2 * _context;

/// 接缝前后各多少个采样用来渐变。要小于 [_context] 减去模型自己留的边（3072），渐变用到的才都是算准了的部分。
const _fade = 1024;

Future<void> _worker((_Job, SendPort) args) async {
  final (job, out) = args;
  RandomAccessFile? reader;
  final sinks = <IOSink>[];
  _Native? native;
  Pointer<Void> engine = nullptr;
  final left = calloc<Float>(_call), right = calloc<Float>(_call);
  final channels = calloc<Pointer<Float>>(2);
  channels[0] = left;
  channels[1] = right;
  try {
    native = _Native.load();
    engine = native.create(job.model, job.threads);
    if (engine == nullptr) throw StateError('人声分离模型加载失败');
    if (native.stems(engine) < 2) throw StateError('人声分离模型不是“人声 + 伴奏”两条的');
    if (native.sampleRate(engine) != _sampleRate) throw StateError('人声分离模型的采样率不是 $_sampleRate');

    final file = File(job.input);
    final total = file.lengthSync() ~/ 8;
    reader = await file.open();
    sinks.addAll([File(job.vocals).openWrite(), File(job.music).openWrite()]);
    final l = left.asTypedList(_call), r = right.asTypedList(_call);
    // 上一段在接缝前后的那一小截（双声道交错），等下一段来了一起渐变。
    final tails = [Float32List(_fade * 4), Float32List(_fade * 4)];

    for (var pos = 0; pos < total; pos += _keep) {
      final keep = total - pos < _keep ? total - pos : _keep;
      final first = pos == 0, last = pos + keep >= total;
      // 这一段要交给模型的范围 [lo, hi)，超出文件的部分是静音。
      final lo = pos - _context, hi = pos + keep + _context;
      final len = hi - lo;
      l.fillRange(0, len, 0);
      r.fillRange(0, len, 0);
      final from = lo < 0 ? 0 : lo, to = hi > total ? total : hi;
      await reader.setPosition(from * 8);
      final bytes = await reader.read((to - from) * 8);
      // 读出来的字节不一定按 4 对齐，拷一份再当浮点数看。
      final data = Float32List.view(Uint8List.fromList(bytes).buffer, 0, bytes.length ~/ 8 * 2);
      final offset = from - lo;
      for (var i = 0; i < data.length ~/ 2; i++) {
        l[offset + i] = data[i * 2];
        r[offset + i] = data[i * 2 + 1];
      }

      final result = native.process(engine, channels, 2, len, _sampleRate);
      if (result == nullptr) throw StateError('人声分离失败');
      try {
        if (result.ref.numStems < 2) throw StateError('人声分离只给了 ${result.ref.numStems} 条结果');
        // 这次往文件里写 [pos + start, pos + end)：开头往前多写一截（和上一段渐变的部分），结尾留一截给下一段。
        final start = first ? 0 : -_fade, end = last ? keep : keep - _fade;
        for (var s = 0; s < 2; s++) {
          final stem = result.ref.stems[s];
          if (stem.n < len || stem.numChannels < 1) {
            throw StateError('人声分离给的结果太短：${stem.n}，应该是 $len');
          }
          final a = stem.samples[0].asTypedList(stem.n);
          final b = stem.numChannels > 1 ? stem.samples[1].asTypedList(stem.n) : a;
          final tail = tails[s];
          final block = Float32List((end - start) * 2);
          for (var t = start; t < end; t++) {
            var x = a[_context + t], y = b[_context + t];
            if (!first && t < _fade) {
              final i = t + _fade;
              final w = i / (2 * _fade);
              x = tail[i * 2] * (1 - w) + x * w;
              y = tail[i * 2 + 1] * (1 - w) + y * w;
            }
            block[(t - start) * 2] = x;
            block[(t - start) * 2 + 1] = y;
          }
          sinks[s].add(block.buffer.asUint8List());
          if (!last) {
            for (var i = 0; i < 2 * _fade; i++) {
              tail[i * 2] = a[_context + keep - _fade + i];
              tail[i * 2 + 1] = b[_context + keep - _fade + i];
            }
          }
        }
      } finally {
        native.destroyOutput(result);
      }
      // 写得比磁盘快时等一等，免得声音数据都堆在内存里。
      await Future.wait([for (final s in sinks) s.flush()]);
      out.send(('progress', (pos + keep) / total));
    }
    for (final s in sinks) {
      await s.close();
    }
    sinks.clear();
    out.send('done');
  } catch (e) {
    out.send(('error', e is StateError ? e.message : '$e'));
  } finally {
    for (final s in sinks) {
      try {
        await s.close();
      } catch (_) {}
    }
    await reader?.close();
    if (engine != nullptr) native?.destroy(engine);
    calloc
      ..free(left)
      ..free(right)
      ..free(channels);
  }
}

// ---------------------------------------------------------------------------
// 原生库的 C 接口（sherpa-onnx/c-api/c-api.h 的 “Source separation” 一节，2.0.4）
// ---------------------------------------------------------------------------

final class _SpleeterConfig extends Struct {
  external Pointer<Utf8> vocals;
  external Pointer<Utf8> accompaniment;
}

final class _UvrConfig extends Struct {
  external Pointer<Utf8> model;
}

final class _ModelConfig extends Struct {
  external _SpleeterConfig spleeter;
  external _UvrConfig uvr;
  @Int32()
  external int numThreads;
  @Int32()
  external int debug;
  external Pointer<Utf8> provider;
}

final class _Config extends Struct {
  external _ModelConfig model;
}

final class _Stem extends Struct {
  external Pointer<Pointer<Float>> samples;
  @Int32()
  external int numChannels;
  @Int32()
  external int n;
}

final class _Output extends Struct {
  external Pointer<_Stem> stems;
  @Int32()
  external int numStems;
  @Int32()
  external int sampleRate;
}

class _Native {
  _Native._(DynamicLibrary lib)
    : _create = lib.lookupFunction<Pointer<Void> Function(Pointer<_Config>), Pointer<Void> Function(Pointer<_Config>)>(
        'SherpaOnnxCreateOfflineSourceSeparation',
      ),
      destroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
        'SherpaOnnxDestroyOfflineSourceSeparation',
      ),
      sampleRate = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'SherpaOnnxOfflineSourceSeparationGetOutputSampleRate',
      ),
      stems = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'SherpaOnnxOfflineSourceSeparationGetNumberOfStems',
      ),
      process = lib
          .lookupFunction<
            Pointer<_Output> Function(Pointer<Void>, Pointer<Pointer<Float>>, Int32, Int32, Int32),
            Pointer<_Output> Function(Pointer<Void>, Pointer<Pointer<Float>>, int, int, int)
          >('SherpaOnnxOfflineSourceSeparationProcess'),
      destroyOutput = lib.lookupFunction<Void Function(Pointer<_Output>), void Function(Pointer<_Output>)>(
        'SherpaOnnxDestroySourceSeparationOutput',
      );

  /// 和 sherpa_onnx 包找原生库的办法一样：苹果系统上库已经链接进 App，其余平台按文件名打开。
  factory _Native.load() => _Native._(switch (Platform.operatingSystem) {
    'macos' || 'ios' => DynamicLibrary.process(),
    'windows' => DynamicLibrary.open('sherpa-onnx-c-api.dll'),
    _ => DynamicLibrary.open('libsherpa-onnx-c-api.so'),
  });

  final Pointer<Void> Function(Pointer<_Config>) _create;
  final void Function(Pointer<Void>) destroy;
  final int Function(Pointer<Void>) sampleRate;
  final int Function(Pointer<Void>) stems;
  final Pointer<_Output> Function(Pointer<Void>, Pointer<Pointer<Float>>, int, int, int) process;
  final void Function(Pointer<_Output>) destroyOutput;

  /// 结构体里 Spleeter 那一项留空，原生库就按 UVR 模型来跑。
  Pointer<Void> create(String model, int threads) {
    final c = calloc<_Config>();
    final strings = ['', model, 'cpu'].map((s) => s.toNativeUtf8()).toList();
    try {
      c.ref.model.spleeter.vocals = strings[0];
      c.ref.model.spleeter.accompaniment = strings[0];
      c.ref.model.uvr.model = strings[1];
      c.ref.model.numThreads = threads;
      c.ref.model.debug = 0;
      c.ref.model.provider = strings[2];
      return _create(c);
    } finally {
      strings.forEach(calloc.free);
      calloc.free(c);
    }
  }
}

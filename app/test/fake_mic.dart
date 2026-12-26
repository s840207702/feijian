import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian/src/services/mic.dart';
import 'package:feijian_core/feijian_core.dart';

/// 假麦克风：按真实速度把准备好的声音一小块一小块送出来，放完接着送很轻的底噪。
class FakeMic implements Mic {
  FakeMic({this.sound, this.allow = true, List<MicDevice>? list}) : list = list ?? [builtIn];

  static const builtIn = MicDevice('built-in', 'MacBook Pro 麦克风');
  static const usb = MicDevice('usb', 'USB 麦克风');

  /// 48kHz 单声道 16 位。
  Int16List? sound;
  bool allow;

  /// 装作系统缺“媒体功能”。
  bool noMedia = false;
  List<MicDevice> list;
  MicDevice? opened;
  int closed = 0;
  bool disposed = false;

  StreamController<Uint8List>? _stream;
  Timer? _timer;
  int _at = 0;
  final _random = math.Random(7);

  static const _block = takeSampleRate ~/ 50;

  /// 从头开始“说”。
  void speak() => _at = 0;

  /// 不等时间，直接送一段进去。
  void push(Int16List data) => _stream?.add(Uint8List.sublistView(Int16List.fromList(data)));

  /// 拔掉。
  void unplug(MicDevice device) {
    list = [...list]..remove(device);
    _timer?.cancel();
    unawaited(_stream?.close());
  }

  @override
  Future<bool> allowed() async => noMedia ? throw const MediaFeatureMissing() : allow;

  @override
  Future<List<MicDevice>> devices() async => [...list];

  @override
  Future<Stream<Uint8List>> open(MicDevice? device) async {
    opened = device ?? list.first;
    _timer?.cancel();
    final stream = _stream = StreamController<Uint8List>();
    if (sound != null) {
      _at = sound!.length;
      _timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
        final out = Int16List(_block);
        for (var i = 0; i < _block; i++, _at++) {
          out[i] = _at < sound!.length ? sound![_at] : _random.nextInt(40) - 20;
        }
        if (!stream.isClosed) stream.add(Uint8List.sublistView(out));
      });
    }
    return stream.stream;
  }

  @override
  Future<void> close() async {
    closed++;
    _timer?.cancel();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

/// 一段声音：[parts] 是（秒数，幅度）一段接一段，幅度 0 是安静。
Int16List tone(List<(double, double)> parts) {
  final random = math.Random(3);
  final out = <int>[];
  for (final (seconds, level) in parts) {
    for (var i = 0; i < seconds * takeSampleRate; i++) {
      final v = level * math.sin(2 * math.pi * 220 * i / takeSampleRate) + (random.nextDouble() - 0.5) * 0.0006;
      out.add((v * 32767).round());
    }
  }
  return Int16List.fromList(out);
}

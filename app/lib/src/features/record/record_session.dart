import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;

/// 一次录音的临时文件夹（5.53.0）：里面是边录边写的 `take_N.pcm`、一份写着补在哪里的 `session.json` 和一把锁。
///
/// 锁由开着的非剪占着，软件退出、被强制结束时系统自动松开：下次打开录音面板，没人占着的就是上次没存的，能找回来。
class RecordSession {
  RecordSession._(this.dir, this._lock);

  final Directory dir;
  final RandomAccessFile? _lock;

  /// 这个进程自己开着的（同一个进程里再去占同一把锁，macOS 不会拦）。
  static final Set<String> _mine = {};

  /// 没存的录音留这么久。
  static const keep = Duration(days: 7);

  static const _info = 'session.json';

  /// [source] 等是补录的位置；自由录音为空。
  static Future<RecordSession> create(Directory root, {String? source, double? start}) async {
    final dir = await (await root.create(recursive: true)).createTemp('take_');
    _mine.add(dir.path);
    RandomAccessFile? lock;
    try {
      lock = await File(p.join(dir.path, 'lock')).open(mode: FileMode.write);
      await lock.lock(FileLock.exclusive);
      await File(p.join(dir.path, _info)).writeAsString(jsonEncode({'source': ?source, 'start': ?start}));
    } on FileSystemException {
      // 锁不上、写不进说明不影响录音，只是这次意外退出后可能找不回来。
    }
    return RecordSession._(dir, lock);
  }

  Future<void> delete() async {
    try {
      await _lock?.close();
    } on FileSystemException {
      // 松不开的关软件时系统会松。
    }
    await _remove(dir);
    _mine.remove(dir.path);
  }

  static Future<void> _remove(Directory dir) async {
    // Windows 上刚停掉的 FFmpeg、刚松开的锁要过一会儿才放开文件，多试几次（5.54.6）。
    for (var i = 0; ; i++) {
      try {
        await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (!dir.existsSync() || i >= 4) return; // 实在删不掉的下次打开再说
        await Future<void>.delayed(Duration(milliseconds: 150 * (i + 1)));
      }
    }
  }

  /// 上次没存的录音。补录只认同一个文件、同一个位置的；自由录音认全部。太短的、放了 [keep] 以上的顺手删掉。
  static Future<List<File>> leftovers(Directory root, {String? source, double? start, DateTime? now}) async {
    final out = <File>[];
    if (!root.existsSync()) return out;
    final old = (now ?? DateTime.now()).subtract(keep);
    for (final dir in root.listSync().whereType<Directory>()) {
      if (_mine.contains(dir.path) || !await _free(dir)) continue;
      final takes = dir.listSync().whereType<File>().where((f) {
        return RegExp(r'^take_\d+\.pcm$').hasMatch(p.basename(f.path)) && f.lengthSync() >= takeSampleRate * 2 * 0.3;
      }).toList()..sort((a, b) => _no(a).compareTo(_no(b)));
      if (takes.isEmpty || takes.every((f) => f.lastModifiedSync().isBefore(old))) {
        // 刚建好、锁还没来得及上的不碰。
        if (dir.statSync().modified.isBefore((now ?? DateTime.now()).subtract(const Duration(minutes: 1)))) {
          await _remove(dir);
        }
        continue;
      }
      if (source != null) {
        final (at, where) = _read(dir);
        if (at == null || where == null || !p.equals(at, source) || (where - (start ?? 0)).abs() > 0.05) continue;
      }
      out.addAll(takes);
    }
    return out;
  }

  static int _no(File f) => int.parse(RegExp(r'\d+').firstMatch(p.basename(f.path))!.group(0)!);

  static (String?, double?) _read(Directory dir) {
    try {
      final json = jsonDecode(File(p.join(dir.path, _info)).readAsStringSync()) as Map;
      return (json['source'] as String?, (json['start'] as num?)?.toDouble());
    } catch (_) {
      return (null, null);
    }
  }

  /// 没有别的非剪占着。
  static Future<bool> _free(Directory dir) async {
    final file = File(p.join(dir.path, 'lock'));
    if (!file.existsSync()) return true;
    RandomAccessFile? f;
    try {
      f = await file.open(mode: FileMode.append);
      await f.lock(FileLock.exclusive);
      return true;
    } on FileSystemException {
      return false;
    } finally {
      await f?.close();
    }
  }

  /// 找回来的挪进自己的文件夹，原来那个文件夹空了就删掉。
  Future<void> adopt(File take, String to) async {
    await take.rename(to);
    final from = take.parent;
    if (!from.listSync().any((f) => p.extension(f.path) == '.pcm')) await _remove(from);
  }
}

/// 量一遍已经录好的 48kHz 单声道 16 位数据：多少个采样、每帧音量、波形、最高的峰值。在另一个线程里算，长的也不卡。
Future<({int samples, List<double> rms, List<double> peaks, double peak})> measureTake(
  String pcm, {
  required int peakSamples,
}) => Isolate.run(() {
  final analyzer = RmsAnalyzer(takeSampleRate);
  final peaks = <double>[];
  var samples = 0, peak = 0.0, bucket = 0.0, have = 0;
  final file = File(pcm).openSync();
  try {
    while (true) {
      final bytes = file.readSync(1 << 20);
      final n = bytes.length ~/ 2;
      if (n == 0) break;
      final data = Int16List.sublistView(Uint8List.fromList(bytes), 0, n * 2);
      analyzer.addInt16(data);
      samples += n;
      for (final v in data) {
        bucket = math.max(bucket, v.abs() / 32768);
        if (++have == peakSamples) {
          peaks.add(bucket);
          peak = math.max(peak, bucket);
          bucket = 0;
          have = 0;
        }
      }
    }
  } finally {
    file.closeSync();
  }
  return (samples: samples, rms: analyzer.close(), peaks: peaks, peak: math.max(peak, bucket));
});

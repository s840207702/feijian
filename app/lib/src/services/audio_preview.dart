import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// 试听一小段 WAV：用系统自带的播放，不加播放器插件。同一时间只放一条。
///
/// Windows 直接调系统的 `PlaySound`。5.54.2 以前借 PowerShell 的 SoundPlayer 放，它只认 16 位的 WAV，
/// 而录音存的是 24 位，一点就报错退出；每次还要先等 PowerShell 启动半秒。
class AudioPreview {
  AudioPreview._(this._stop);

  final void Function() _stop;
  final _done = Completer<bool>();

  /// 放完、被停掉时完成；放不出来时为 false。
  Future<bool> get done => _done.future;

  /// 停下来。Windows 按长度估的“放完了”可能早一点（声卡慢半拍），那时也照样停一下，免得尾巴还在响。
  void stop() {
    if (_done.isCompleted && !_afterDone) return;
    _stop();
    _finish(true);
  }

  bool _afterDone = false;

  void _finish(bool ok) {
    if (!_done.isCompleted) _done.complete(ok);
  }

  /// 开始放 [wav]，[seconds] 是它多长。
  static Future<AudioPreview> start(String wav, {required double seconds}) async {
    if (Platform.isMacOS) {
      final process = await Process.start('afplay', [wav]);
      final preview = AudioPreview._(process.kill);
      unawaited(process.exitCode.then((code) => preview._finish(code == 0)));
      return preview;
    }
    if (Platform.isWindows) {
      if (!File(wav).existsSync() || !_playSound(wav)) return AudioPreview._(() {}).._finish(false);
      final mine = ++_round;
      late final Timer timer;
      final preview = AudioPreview._(() {
        timer.cancel();
        // 后来又放了别的就不去停它。
        if (mine == _round) _playSound(null);
      }).._afterDone = true;
      // 系统不说什么时候放完，按长度算；声卡要慢半拍才出声，多等一点。到点只是记下放完了，不去掐尾巴。
      timer = Timer(Duration(milliseconds: (seconds * 1000).round() + 250), () => preview._finish(true));
      return preview;
    }
    throw UnsupportedError('这个系统还不能试听');
  }

  static final _play = DynamicLibrary.open('winmm.dll')
      .lookupFunction<Int32 Function(Pointer<Utf16>, IntPtr, Uint32), int Function(Pointer<Utf16>, int, int)>(
        'PlaySoundW',
      );

  /// 第几次放：停的时候只停自己这一条。
  static int _round = 0;

  /// 正在放的那条路径：系统在后台读，放下一条之前不能释放。
  static Pointer<Utf16> _path = nullptr;

  /// 放 [wav]（马上返回，后台放）；null 是停下来。
  static bool _playSound(String? wav) {
    const async = 0x1, noDefault = 0x2, fileName = 0x20000;
    final path = wav == null ? nullptr : wav.toNativeUtf16();
    final ok = _play(path, 0, wav == null ? 0 : async | noDefault | fileName) != 0;
    if (_path != nullptr) calloc.free(_path);
    _path = path;
    return ok;
  }
}

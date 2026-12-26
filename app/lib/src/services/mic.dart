import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart' show takeSampleRate;
import 'package:record/record.dart';

/// 一个能录音的设备。
class MicDevice {
  const MicDevice(this.id, this.name);

  final String id;
  final String name;

  @override
  bool operator ==(Object other) => other is MicDevice && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// 麦克风：面板开着就一直收声音（电平条要用），录不录由上层决定——按下去那一刻不用等设备启动，第一个字不会丢。
/// 界面层只认这个接口，测试里换成假的。
abstract interface class Mic {
  /// 打开录音面板时用哪个麦克风；测试里换成假的。
  static Mic Function() create = SystemMic.new;

  /// 能不能用麦克风；第一次会弹系统的询问框。系统缺录音要用的东西时抛 [MediaFeatureMissing]。
  Future<bool> allowed();

  Future<List<MicDevice>> devices();

  /// 开始收声音：48kHz 单声道 16 位。[device] 为 null 时用系统默认的。设备被拔掉时这条流自己结束。
  Future<Stream<Uint8List>> open(MicDevice? device);

  Future<void> close();

  Future<void> dispose();
}

class SystemMic implements Mic {
  AudioRecorder? _opened;

  /// 查过系统不缺东西才创建：Windows 上缺“媒体功能”时，一创建整个软件就会闪退。
  AudioRecorder get _recorder {
    if (_opened == null && Platform.isWindows && mediaFeatureMissing()) throw const MediaFeatureMissing();
    return _opened ??= AudioRecorder();
  }

  @override
  Future<bool> allowed() async {
    // Windows 版插件一律说“允许”，被隐私设置挡住时到打开那一步才失败，看起来像被别的软件占着（5.54.6）。
    final recorder = _recorder;
    if (Platform.isWindows && await windowsMicBlocked()) return false;
    return recorder.hasPermission();
  }

  @override
  Future<List<MicDevice>> devices() async => [
    for (final d in await _recorder.listInputDevices()) MicDevice(d.id, d.label),
  ];

  @override
  Future<Stream<Uint8List>> open(MicDevice? device) => _recorder.startStream(
    RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: takeSampleRate,
      numChannels: 1,
      device: device == null ? null : InputDevice(id: device.id, label: device.name),
      // 系统的自动增益、降噪、回声消除都不开：它们会把声音弄得和原片不像，要处理的由非剪自己来。
      audioRouteChange: AudioRouteChangeMode.stop,
      streamBufferSize: 1024,
    ),
  );

  @override
  Future<void> close() async {
    await _opened?.stop();
  }

  @override
  Future<void> dispose() async => _opened?.dispose();
}

/// Windows 缺“媒体功能”（N 版没装媒体功能包、精简版系统删掉了），录不了音。
class MediaFeatureMissing implements Exception {
  const MediaFeatureMissing();
}

/// 录音插件要用的系统文件，和 windows/CMakeLists.txt 里推迟加载的那几个一致。
const mediaFeatureDlls = ['MF.dll', 'MFPlat.DLL', 'MFReadWrite.dll'];

bool mediaFeatureMissing([List<String> dlls = mediaFeatureDlls]) {
  for (final dll in dlls) {
    try {
      DynamicLibrary.open(dll);
    } on ArgumentError {
      return true;
    }
  }
  return false;
}

/// Windows 的“隐私 → 麦克风”里关掉了：整台电脑、所有应用、桌面应用，三个开关有一个关着就录不了。读不到的当作没关。
Future<bool> windowsMicBlocked() async {
  const store = r'SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone';
  for (final key in [r'HKLM\' + store, r'HKCU\' + store, r'HKCU\' + store + r'\NonPackaged']) {
    try {
      final r = await Process.run('reg', ['query', key, '/v', 'Value']);
      if (r.exitCode == 0 && consentDenied('${r.stdout}')) return true;
    } on ProcessException {
      return false;
    }
  }
  return false;
}

/// `reg query … /v Value` 的输出里写着 Deny。
bool consentDenied(String regOutput) => RegExp(r'\bValue\s+REG_SZ\s+Deny\b', caseSensitive: false).hasMatch(regOutput);

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// 让 [process]（连同它再启动的程序）跟着非剪一起结束：正常关掉、闪退、被任务管理器结束都算。
///
/// Windows 不会替我们收：非剪关掉后，正在出片的 ffmpeg 还在后台跑，占着电脑、留下没写完的视频（2026-12-17 实测）。
/// 做法是放进一个“作业对象”，它唯一的句柄在非剪手里，非剪一没，系统就把里面的程序全部结束。
/// macOS 退出时由 AppDelegate 收，这里什么都不做。
///
/// 只给干活的程序用。更新时换新版的那个小程序、打开的网页和文件夹要活得比非剪久，不能放进来。
void endWithApp(Process process) {
  if (!Platform.isWindows) return;
  final job = _job;
  if (job == 0) return;
  final k = _kernel;
  const setQuota = 0x0100, terminate = 0x0001;
  final h = k.open(setQuota | terminate, 0, process.pid);
  if (h == 0) return; // 已经跑完了
  k.assign(job, h);
  k.close(h);
}

/// 和 [Process.run] 一样跑完拿结果，只是跟着非剪一起结束（5.54.6：读关键帧、运镜预览、解压模型原来漏了）。
Future<ProcessResult> runWithApp(
  String executable,
  List<String> arguments, {
  Encoding stdoutEncoding = systemEncoding,
  Encoding stderrEncoding = systemEncoding,
  Duration? timeout,
}) async {
  final process = await Process.start(executable, arguments);
  endWithApp(process);
  unawaited(process.stdin.close().catchError((_) {}));
  final out = process.stdout.transform(stdoutEncoding.decoder).join();
  final err = process.stderr.transform(stderrEncoding.decoder).join();
  // 给了 [timeout] 时，到点还没结束就结束它（退出码当作失败）。
  final timer = timeout == null ? null : Timer(timeout, process.kill);
  final code = await process.exitCode;
  timer?.cancel();
  return ProcessResult(process.pid, code, await out, await err);
}

final _kernel = () {
  final lib = DynamicLibrary.open('kernel32.dll');
  return (
    create: lib
        .lookupFunction<IntPtr Function(Pointer<Void>, Pointer<Utf16>), int Function(Pointer<Void>, Pointer<Utf16>)>(
          'CreateJobObjectW',
        ),
    set: lib
        .lookupFunction<
          Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
          int Function(int, int, Pointer<Void>, int)
        >('SetInformationJobObject'),
    assign: lib.lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>('AssignProcessToJobObject'),
    open: lib.lookupFunction<IntPtr Function(Uint32, Int32, Uint32), int Function(int, int, int)>('OpenProcess'),
    close: lib.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle'),
  );
}();

/// 作业对象的句柄，一直开着，非剪退出时由系统关。建不了时为 0（照旧运行，只是不能跟着结束）。
final int _job = () {
  final k = _kernel;
  final job = k.create(nullptr, nullptr);
  if (job == 0) return 0;
  // JOBOBJECT_EXTENDED_LIMIT_INFORMATION（64 位）共 144 字节，LimitFlags 在第 16 字节。
  const extendedLimit = 9, size = 144, flagsOffset = 16, killOnJobClose = 0x2000;
  final info = calloc<Uint8>(size);
  try {
    (info + flagsOffset).cast<Uint32>().value = killOnJobClose;
    if (k.set(job, extendedLimit, info.cast(), size) != 0) return job;
    k.close(job);
    return 0;
  } finally {
    calloc.free(info);
  }
}();

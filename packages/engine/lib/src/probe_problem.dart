import 'dart:async';
import 'dart:io';

/// ffprobe 跑起来了，但这个文件读不了（[message] 是它报的错）。程序本身打不开时抛的是普通的 [ProcessException]。
class ProbeFailedException extends ProcessException {
  const ProbeFailedException(super.executable, super.arguments, super.message, super.errorCode);
}

/// 一个文件为什么读不出来。[advice] 是给用户看的一句话：什么原因、怎么办。
enum ProbeProblem {
  busy('正被别的软件占用。关掉正在用它的软件（剪辑、下载、网盘），再拖一次', passing: true),
  denied('没有权限读。换个文件夹放，或在系统设置里允许非剪访问', passing: true),
  disk('硬盘读取出错。检查移动硬盘、网络盘有没有连好，再拖一次', passing: true),
  tool('非剪自带的读取程序打不开，可能被杀毒软件拦了。在杀毒软件里放行非剪，再拖一次', passing: true),
  slow('等了 60 秒还没读完。检查移动硬盘、网络盘是不是太慢或断开了'),
  missing('文件找不到了，可能被移走或改了名'),
  // MP4 没下完和内容坏了，ffprobe 报的是同一句话，分不开，所以两种都说。
  unfinished('文件不完整：还没下载完、没导出完，或者已经坏了'),
  broken('文件可能坏了，或者不是视频'),
  noPicture('里面没有画面'),
  noDuration('文件里没有写时长。用剪辑软件重新导出一份再试');

  const ProbeProblem(this.advice, {this.passing = false});

  final String advice;

  /// 常常过一会儿自己就好（别的软件刚放手、杀毒软件刚扫完）：值得马上再读一次。
  final bool passing;

  /// [error] 是读 [path] 时抛出的错。
  static Future<ProbeProblem> of(Object error, String path) async {
    if (error is TimeoutException) return slow;
    if (error is ProcessException && error is! ProbeFailedException) return tool;
    // ffprobe 在 Windows 上把“被占用”和“没权限”都报成 Permission denied：自己打开一次，看系统怎么说。
    if (await _open(path) case final problem?) return problem;
    final text = error is ProcessException ? error.message : '$error';
    if (text.contains('Permission denied') || text.contains('Operation not permitted')) {
      // ffprobe 打不开、这会儿又打得开：刚才被占着，现在放手了。
      return Platform.isWindows ? busy : denied;
    }
    if (text.contains('Input/output error') || text.contains('I/O error')) return disk;
    if (text.contains('moov atom not found')) return unfinished;
    return broken;
  }

  static Future<ProbeProblem?> _open(String path) async {
    RandomAccessFile? file;
    final opening = File(path).open();
    try {
      // 断开的网络盘可能一直不回话：等几秒就不等了。
      file = await opening.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          // 不等了，但过后打开的也要关上，不然一直占着（5.54.6）。
          unawaited(opening.then((f) => f.close(), onError: (_) {}).then((_) {}, onError: (_) {}));
          throw TimeoutException('打开文件超时');
        },
      );
      // 别的软件可能只锁住内容：打得开，读的时候才报错。
      await file.read(1).timeout(const Duration(seconds: 5));
      return null;
    } on TimeoutException {
      return disk;
    } on PathNotFoundException {
      return missing;
    } on FileSystemException catch (e) {
      return fromSystemError(e.osError?.errorCode, windows: Platform.isWindows);
    } finally {
      unawaited(file?.close().then((_) {}, onError: (_) {}));
    }
  }

  /// 系统打开文件时报的错误号。认不出的当作硬盘读取出错。
  static ProbeProblem fromSystemError(int? code, {required bool windows}) => windows
      ? switch (code) {
          32 || 33 => busy, // ERROR_SHARING_VIOLATION、ERROR_LOCK_VIOLATION
          5 => denied,
          2 || 3 => missing,
          _ => disk,
        }
      : switch (code) {
          1 || 13 => denied,
          2 => missing,
          _ => disk,
        };
}

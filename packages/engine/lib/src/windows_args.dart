/// Windows 上交给 ffmpeg 之前对参数做的两处调整（Mac 上原样用）。
library;

/// 给自带的 AAC 编码器换成 fast 算法。
///
/// Windows 随包的 ffmpeg（BtbN n9.1）用默认的 twoloop 算法时，单声道按 192k 编码会死循环：进程一直占着一个核，
/// 永远不结束（2026-12-15 实测 1153 种组合里有 15 种）。
/// fast 算法一种都不卡；拿真人口播、口播加配乐和原声比，
/// 128k、192k 比原来更接近原声，纯人声 256k 略低（信噪比 45 dB 以上）。
/// Mac 随包的那份没有这个问题，不动。
List<String> avoidAacHang(List<String> args) {
  final out = <String>[];
  for (final (i, a) in args.indexed) {
    out.add(a);
    final before = i == 0 ? '' : args[i - 1];
    if (a == 'aac' && (before.startsWith('-c:a') || before == '-acodec' || before.startsWith('-codec:a'))) {
      out.addAll(['-aac_coder', 'fast']);
    }
  }
  return out;
}

/// Windows 的一条命令最长 32767 个字符，留些余量给程序路径和引号。
const kWindowsCommandLimit = 30000;

/// 命令太长时，`-filter_complex` 的内容要改从文件读（`-/filter_complex 文件`）：返回它的内容在 [args] 里是第几个；
/// 不用改时返回 null。混剪一条成片有三四十段时，滤镜就有两三万字符。
int? oversizedFilterIndex(List<String> args, {int limit = kWindowsCommandLimit}) {
  if (args.fold<int>(0, (n, a) => n + a.length + 3) <= limit) return null;
  final i = args.indexOf('-filter_complex');
  return i < 0 || i + 1 >= args.length ? null : i + 1;
}

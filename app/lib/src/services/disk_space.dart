import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// [dir] 所在的磁盘还剩多少字节；问不到时返回 null。
Future<int?> freeDiskBytes(String dir) async {
  try {
    if (Platform.isWindows) return _windows(dir);
    final r = await Process.run('/bin/df', ['-Pk', dir]);
    if (r.exitCode != 0) return null;
    final cells = '${r.stdout}'.trim().split('\n').last.split(RegExp(r'\s+'));
    // 盘名里可能有空格，从“已用百分比”那一格往前数。
    final at = cells.indexWhere((c) => RegExp(r'^\d+%$').hasMatch(c));
    final kb = at > 0 ? int.tryParse(cells[at - 1]) : null;
    return kb == null ? null : kb * 1024;
  } catch (_) {
    return null;
  }
}

int? _windows(String dir) {
  final path = dir.toNativeUtf16();
  final free = calloc<Uint64>();
  try {
    final ask = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
          int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
        >('GetDiskFreeSpaceExW');
    return ask(path, free, nullptr, nullptr) == 0 ? null : free.value;
  } finally {
    calloc
      ..free(path)
      ..free(free);
  }
}

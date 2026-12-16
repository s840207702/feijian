import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:material_ui/material_ui.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// 桌面路径和“在访达 / 资源管理器中显示”。
class DesktopPaths {
  /// 集成测试把输出重定向到临时目录，避免写到真实桌面。
  @visibleForTesting
  static String? debugDesktopOverride;

  /// 为 true 时处理完成后不自动打开访达/资源管理器（集成测试用）。
  static bool suppressAutoReveal = false;

  /// Windows 上系统告诉我们的真实桌面、下载位置（启动时用 [init] 取一次）。
  static String? _windowsDesktop, _windowsDownloads;

  /// 启动时调用：Windows 上向系统要真实的桌面、下载位置（OneDrive、企业重定向、自己挪到 D 盘的都算在内）。
  static Future<void> init() async {
    if (!Platform.isWindows) return;
    _windowsDesktop = _knownFolder(0xB4BFCC3A, 0xDB2C, 0x424C, [0xB0, 0x29, 0x7F, 0xE9, 0x9A, 0x87, 0xC6, 0x41]);
    _windowsDownloads = _knownFolder(0x374DE290, 0x123F, 0x4565, [0x91, 0x64, 0x39, 0xC4, 0x92, 0x5E, 0x46, 0x7B]);
  }

  /// 问系统要一个已知文件夹（`SHGetKnownFolderPath`）；取不到、不存在时返回 null。
  static String? _knownFolder(int a, int b, int c, List<int> d) {
    final guid = calloc<Uint8>(16);
    final out = calloc<Pointer<Utf16>>();
    try {
      guid.cast<Uint32>().value = a;
      (guid + 4).cast<Uint16>().value = b;
      (guid + 6).cast<Uint16>().value = c;
      for (final (i, v) in d.indexed) {
        (guid + 8 + i).value = v;
      }
      final get = DynamicLibrary.open('shell32.dll')
          .lookupFunction<
            Int32 Function(Pointer<Uint8>, Uint32, IntPtr, Pointer<Pointer<Utf16>>),
            int Function(Pointer<Uint8>, int, int, Pointer<Pointer<Utf16>>)
          >('SHGetKnownFolderPath');
      final free = DynamicLibrary.open('ole32.dll')
          .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('CoTaskMemFree');
      final r = get(guid, 0, 0, out);
      final path = r == 0 && out.value != nullptr ? out.value.toDartString() : null;
      free(out.value.cast());
      return path != null && Directory(path).existsSync() ? path : null;
    } catch (_) {
      return null;
    } finally {
      calloc
        ..free(guid)
        ..free(out);
    }
  }

  /// 下载文件夹。
  static String downloads() {
    if (_windowsDownloads case final known?) return known;
    final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '';
    return p.join(home, 'Downloads');
  }

  /// 用户桌面目录。Windows 上优先用 [init] 向系统取到的位置；取不到时先看常见的 OneDrive 位置，再按默认位置猜。
  static String desktop() {
    final override = debugDesktopOverride;
    if (override != null) return override;
    if (Platform.isWindows) {
      if (_windowsDesktop case final known?) return known;
      final profile = Platform.environment['USERPROFILE'] ?? '';
      final oneDrive = Platform.environment['OneDrive'];
      if (oneDrive != null) {
        for (final name in ['Desktop', '桌面']) {
          final candidate = p.join(oneDrive, name);
          if (Directory(candidate).existsSync()) return candidate;
        }
      }
      return p.join(profile, 'Desktop');
    }
    return p.join(Platform.environment['HOME'] ?? '', 'Desktop');
  }

  /// 打开文件夹。
  static Future<void> openFolder(String path) async {
    if (Platform.isMacOS) {
      await Process.run('open', [path]);
    } else if (Platform.isWindows) {
      await Process.run('explorer', [path]);
    }
  }

  /// 用系统默认程序打开文件（例如看图）。
  static Future<void> openFile(String path) => openFolder(path);

  /// 在文件管理器里选中文件。
  static Future<void> revealFile(String path) async {
    if (Platform.isMacOS) {
      await Process.run('open', ['-R', path]);
    } else if (Platform.isWindows) {
      await Process.run('explorer', ['/select,', path]);
    }
  }

  static String get fileManagerName => Platform.isWindows ? '资源管理器' : '访达';
}

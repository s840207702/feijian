import 'dart:io';

import 'package:feijian_core/feijian_core.dart' show naturalCompare, writingPrefix;
import 'package:path/path.dart' as p;

/// 展开拖入的路径：文件原样保留，文件夹递归列出其中所有文件。
///
/// 跳过以 `.` 开头的隐藏文件和文件夹（如 macOS 的 `.DS_Store`），也跳过非剪自己正在写的临时文件。结果按自然顺序排序（`2.mp4` 在 `10.mp4` 前）。
/// 读不了的文件夹（没有权限、外接盘中途断开）跳过，不中断整次拖入；传入 [skipped] 时把它们的路径记进去，
/// 由调用方提示用户。
Future<List<String>> collectFiles(Iterable<String> droppedPaths, {List<String>? skipped}) async {
  final files = <String>{};

  Future<void> walk(String dir) async {
    final subdirs = <String>[];
    try {
      await for (final entity in Directory(dir).list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (name.startsWith('.') || name.startsWith(writingPrefix)) continue;
        if (entity is File) {
          files.add(entity.path);
        } else if (entity is Directory) {
          subdirs.add(entity.path);
        }
      }
    } on FileSystemException {
      skipped?.add(dir);
      return;
    }
    for (final sub in subdirs) {
      await walk(sub);
    }
  }

  for (final path in droppedPaths) {
    final type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.file) {
      files.add(path);
    } else if (type == FileSystemEntityType.directory) {
      await walk(path);
    }
  }
  return files.toList()..sort(naturalCompare);
}

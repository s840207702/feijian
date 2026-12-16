import 'package:path/path.dart' as p;

/// 写到一半的文件名开头：成品先写成这个名字，做好了才改成正式的。用户在文件夹里看到也知道是什么；
/// 整理、收集文件时不算它。
const writingPrefix = '非剪写入中_';

/// 计算一批文件的输出路径，规则沿用旧版 `get_unique_filename`：
///
/// * 保留输入文件相对拖入根目录的子目录结构；
/// * 同名文件追加 ` [1]`、` [2]`……
///
/// 和旧版不同的是：旧版只检查磁盘上已存在的文件，同一批并发任务
/// 还没写出文件时可能撞名；这里同时记住本批已经分配过的路径。
class OutputPlanner {
  OutputPlanner({required this.outputRoot, required this.exists, p.Context? context}) : _p = context ?? p.context;

  /// 输出根目录。
  final String outputRoot;

  /// 判断路径在磁盘上是否已存在。由调用方注入，core 不碰文件系统。
  final bool Function(String path) exists;

  final p.Context _p;
  final Set<String> _reserved = {};

  /// [input] 是输入文件，[baseDir] 是拖入的根目录，
  /// [baseName] 是不含扩展名的输出文件名，[extension] 带点，例如 `.wav`。
  String plan({required String input, required String baseDir, required String baseName, required String extension}) {
    final relDir = _relativeDir(input, baseDir);
    final dir = relDir.isEmpty ? outputRoot : _p.join(outputRoot, relDir);

    var candidate = _p.join(dir, '$baseName$extension');
    var counter = 1;
    while (_taken(candidate)) {
      candidate = _p.join(dir, '$baseName [$counter]$extension');
      counter++;
    }
    _reserved.add(_key(candidate));
    return candidate;
  }

  String _relativeDir(String input, String baseDir) {
    if (baseDir.isEmpty || !_p.isWithin(baseDir, input)) return '';
    final rel = _p.dirname(_p.relative(input, from: baseDir));
    return rel == '.' ? '' : rel;
  }

  bool _taken(String path) => _reserved.contains(_key(path)) || exists(path);

  // Windows 和 macOS 的默认文件系统都不区分大小写。
  String _key(String path) => _p.normalize(path).toLowerCase();
}

/// 拖入多个路径时的根目录，沿用旧版 `os.path.commonpath` 的逻辑。
///
/// [isDirectory] 由调用方注入。没有共同的上级目录（例如分别来自两块磁盘，或只在根目录 `/`、`C:\` 相同）时
/// 返回空字符串：输出不再按整条绝对路径建一串目录，而是直接放进输出根目录。Windows 路径比较不区分大小写。
String commonBaseDir(List<String> droppedPaths, {required bool Function(String path) isDirectory, p.Context? context}) {
  final ctx = context ?? p.context;
  if (droppedPaths.isEmpty) {
    throw ArgumentError.value(droppedPaths, 'droppedPaths', '不能为空');
  }
  if (droppedPaths.length == 1) {
    final only = droppedPaths.single;
    return isDirectory(only) ? only : ctx.dirname(only);
  }

  final windows = ctx.style == p.Style.windows;
  String key(String part) => windows ? part.toLowerCase() : part;
  final split = droppedPaths.map((e) => ctx.split(ctx.normalize(e))).toList();
  final common = <String>[];
  for (var i = 0; ; i++) {
    if (split.any((parts) => i >= parts.length)) break;
    final part = split.first[i];
    if (split.any((parts) => key(parts[i]) != key(part))) break;
    common.add(part);
  }
  // 只有根目录相同（或连根目录都不同）时不算共同目录。
  if (common.length <= 1) return '';
  final joined = ctx.joinAll(common);
  final base = isDirectory(joined) ? joined : ctx.dirname(joined);
  return ctx.split(base).length <= 1 ? '' : base;
}

/// 批量导出目录名，例如 `非丨觅音导出_20261129_183005`。
String timestampedFolderName(String prefix, DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${now.year}${two(now.month)}${two(now.day)}_'
      '${two(now.hour)}${two(now.minute)}${two(now.second)}';
  return '${prefix}_$stamp';
}

import 'package:path/path.dart' as p;

/// 测试里写的 `/a/b` 换成当前系统的写法（Windows 上是 `\\a\\b`），和用 p.join 拼出来的成品路径对得上。
String native(String path) => path.replaceAll('/', p.separator);

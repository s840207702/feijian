/// 多个模块共用的小工具：文件名自然排序、帧率解析。
library;

/// 4.0 的 `natural_sort_key`：`part_2` 排在 `part_10` 前面。
///
/// 数字段按数值比较，但不转成整数（文件名里 20 位以上的数字会让整数溢出）：
/// 去掉前导零后先比位数，再逐位比。
int naturalCompare(String a, String b) {
  final re = RegExp(r'(\d+)');
  List<(bool, String)> key(String s) {
    final parts = <(bool, String)>[];
    var last = 0;
    for (final m in re.allMatches(s)) {
      if (m.start > last) parts.add((false, s.substring(last, m.start).toLowerCase()));
      final digits = m.group(0)!.replaceFirst(RegExp(r'^0+(?=\d)'), '');
      parts.add((true, digits));
      last = m.end;
    }
    if (last < s.length) parts.add((false, s.substring(last).toLowerCase()));
    return parts;
  }

  final ka = key(a), kb = key(b);
  for (var i = 0; i < ka.length && i < kb.length; i++) {
    final (xNum, x) = ka[i];
    final (yNum, y) = kb[i];
    final c = xNum && yNum ? (x.length != y.length ? x.length.compareTo(y.length) : x.compareTo(y)) : x.compareTo(y);
    if (c != 0) return c;
  }
  return ka.length.compareTo(kb.length);
}

/// 解析 ffprobe 的 `r_frame_rate`，例如 `30000/1001`。
double parseFrameRate(String? value) {
  if (value == null || value.isEmpty) return 30.0;
  if (!value.contains('/')) return double.tryParse(value) ?? 30.0;
  final parts = value.split('/');
  final num = double.tryParse(parts[0]) ?? 0;
  final den = double.tryParse(parts[1]) ?? 1;
  return den == 0 ? 30.0 : num / den;
}

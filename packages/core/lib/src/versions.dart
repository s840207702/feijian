/// 比较 `1.2.3` 形式的版本号；`+` 后的构建号忽略。
int compareVersions(String a, String b) {
  List<int> parts(String v) => [for (final s in v.split('+').first.split('.')) int.tryParse(s) ?? 0];
  final pa = parts(a), pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

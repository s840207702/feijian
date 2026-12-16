import 'asr_transcript.dart';
import 'script_align.dart';

/// 常用词纠正表：用户自己记下“总是识别错的词”，识别完直接替换（不用 AI、不联网）。
///
/// 一行一条：`分剪=非剪`（左边是识别出来的错写法，右边是对的）；同一个词有几种错法用顿号隔开：`分剪、飞剪=非剪`。
/// 只写一个词（`豆包电脑版`）表示“这是我常说的词”，不做替换，只在 AI 校对时告诉模型。
class WordTable {
  const WordTable({this.corrections = const {}, this.terms = const []});

  /// 错的写法 → 对的写法。
  final Map<String, String> corrections;

  /// 常说的词（含所有“对的写法”），交给 AI 校对参考。
  final List<String> terms;

  bool get isEmpty => corrections.isEmpty && terms.isEmpty;
}

final _arrow = RegExp(r'\s*(?:=>|->|＝|=|→)\s*');
final _listSep = RegExp(r'[、,，|/]');

WordTable parseWordTable(String text) {
  final corrections = <String, String>{};
  final terms = <String>{};
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(_arrow);
    if (parts.length == 1) {
      terms.addAll(line.split(_listSep).map((s) => s.trim()).where((s) => s.isNotEmpty));
      continue;
    }
    final right = parts.last.trim();
    if (right.isEmpty || parts.first.trim().isEmpty) continue;
    terms.add(right);
    for (final wrong in parts.first.split(_listSep).map((s) => s.trim())) {
      // 单个字的规则会把所有这个字都换掉，太容易误伤，不收。
      if (_key(wrong).length < 2 || wrong == right) continue;
      corrections[wrong] = right;
    }
  }
  return WordTable(corrections: corrections, terms: terms.toList());
}

final _keep = RegExp(r'[㐀-鿿A-Za-z0-9]');

/// 比较用：去掉空格和标点，英文不分大小写。
String _key(String s) => s.split('').where(_keep.hasMatch).join().toLowerCase();

/// 按纠正表替换识别出的词。只在完整的词上替换（不会从一个英文单词中间切开），长的写法优先；
/// 替换后的字平分原来那几个字的时间，标点和停顿留在最后一个字上。返回新的词和改了哪些。
(List<AsrWord>, List<ScriptFix>) applyCorrections(List<AsrWord> words, Map<String, String> corrections) {
  final rules = [
    for (final e in corrections.entries)
      if (_key(e.key).length >= 2) (_key(e.key), e.value),
  ]..sort((a, b) => b.$1.length.compareTo(a.$1.length));
  if (rules.isEmpty || words.isEmpty) return (words, const []);

  final keys = [for (final w in words) _key(w.text)];
  final out = <AsrWord>[];
  final fixes = <ScriptFix>[];
  var i = 0;
  while (i < words.length) {
    var matched = false;
    for (final (wrong, right) in rules) {
      // 从第 i 个词开始往后拼，正好拼成 wrong 才算。
      var j = i, at = 0;
      while (j < words.length && at < wrong.length && keys[j].isNotEmpty && wrong.startsWith(keys[j], at)) {
        at += keys[j].length;
        j++;
      }
      if (at != wrong.length) continue;
      final src = words.sublist(i, j);
      // 词和词之间有标点或停顿：不是一个词。
      if (src.take(src.length - 1).any((w) => w.punct.isNotEmpty || w.breakAfter > 0)) continue;
      final fresh = scriptWordsOf(right);
      if (fresh.isEmpty) continue;
      final from = src.map((w) => w.text).join(src.any((w) => w.isLatin) ? ' ' : '');
      if (fresh.map((w) => w.text).join() != src.map((w) => w.text).join())
        fixes.add(ScriptFix(src.first.start, from, right));
      out.addAll(retimeWords(fresh, src));
      i = j;
      matched = true;
      break;
    }
    if (!matched) out.add(words[i++]);
  }
  return (out, fixes);
}

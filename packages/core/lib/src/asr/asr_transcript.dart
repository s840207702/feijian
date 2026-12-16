import 'dart:math' as math;

import '../edit/transcript.dart';
import '../subtitle/subtitle.dart';
import 'common_words.dart';
import 'number_format.dart';
import 'script_align.dart';
import 'word_table.dart';

/// 本地语音识别交回的原始结果 → 逐字稿（带逐字时间、按语义和停顿断好的句子）。
///
/// 识别模型（Paraformer）每段只给“字 + 起始时间”，没有标点、英文是 `de@@ ep` 这样的分片、数字是汉字。
/// 这里做四件事：拼回英文单词、把标点模型加的标点对回每个字、汉字数字转阿拉伯数字（保守）、断成字幕长度的句子。

/// 模型交回的一个 token：一个汉字或一个英文分片（以 `@@` 结尾表示和下一个连成一个词），[start] 是绝对时间（秒）。
class AsrToken {
  const AsrToken(this.text, this.start);

  final String text;
  final double start;
}

/// 一段说话（断句模型切出来的一段），[punctuated] 是标点模型加过标点的整段文字；没有标点模型时为空。
class AsrSegment {
  const AsrSegment({required this.start, required this.end, required this.tokens, this.punctuated = ''});

  final double start;
  final double end;
  final List<AsrToken> tokens;
  final String punctuated;
}

/// 断句参数。长度按“显示宽度”算：一个汉字算 1，数字和英文字母算半个。
class AsrLineOptions {
  const AsrLineOptions({this.target = 10, this.max = 14, this.min = 4});

  /// 理想长度；超过 [max] 一定拆开；短于 [min] 的小句尽量并进相邻的句子。
  final double target;
  final double max;
  final double min;
}

/// 识别结果 → 逐字稿。[duration] 是原片时长；[script] 是口播稿（选填），[onAligned] 收到对稿的结果。
Transcript transcriptFromAsr(
  List<AsrSegment> segments, {
  required double duration,
  AsrLineOptions options = const AsrLineOptions(),
  String? script,
  void Function(ScriptAlignment alignment)? onAligned,
  Map<String, String> corrections = const {},
  void Function(List<ScriptFix> fixes)? onCorrected,
}) {
  final words = <AsrWord>[];
  for (final seg in segments) {
    final segWords = asrWords(seg);
    if (segWords.isEmpty) continue;
    segWords.last.breakAfter = math.max(segWords.last.breakAfter, _segmentBreak);
    words.addAll(segWords);
  }
  var formatted = formatChineseNumbers(words);
  // 常用词纠正表：用户记下的“总是识别错的词”，直接替换。
  if (corrections.isNotEmpty) {
    final (fixed, fixes) = applyCorrections(formatted, corrections);
    formatted = fixed;
    if (fixes.isNotEmpty) onCorrected?.call(fixes);
  }
  // 有口播稿：对着稿子改识别错字、用稿子的标点（见 [alignScript]）。
  if (script != null && script.trim().isNotEmpty) {
    final aligned = alignScript(formatted, script);
    formatted = aligned.words;
    onAligned?.call(aligned);
  }
  final lines = splitAsrLines(formatted, options);
  final out = <TranscriptLine>[];
  for (final line in lines) {
    final text = asrLineText(line);
    if (text.isEmpty) continue;
    out.add(
      TranscriptLine(
        no: out.length + 1,
        start: line.first.start,
        end: line.last.end,
        text: text,
        punctuated: asrLinePunctuated(line),
        words: [for (final w in line) TranscriptWord(w.start, w.end, w.text)],
      ),
    );
  }
  final last = out.isEmpty ? 0.0 : out.last.end;
  return Transcript(out, duration: math.max(duration, last));
}

/// 逐字稿的句子 → 字幕。字幕显示到下一句开始（中间停顿不超过 [holdGap] 秒时），最后一句多留 0.3 秒，
/// 免得一句话刚说完字幕就消失、两句之间闪一下空白。
List<SubtitleLine> subtitleLinesFromTranscript(Transcript t, {double holdGap = 1.0}) {
  final out = <SubtitleLine>[];
  for (final (i, l) in t.lines.indexed) {
    var end = l.end;
    if (i + 1 < t.lines.length) {
      final next = t.lines[i + 1].start;
      end = next - l.end <= holdGap ? next : math.min(next, l.end + 0.3);
    } else {
      end = math.min(t.duration, l.end + 0.3);
    }
    out.add(SubtitleLine(l.start, math.max(end, l.start), l.text));
  }
  return out;
}

/// 一个字或一个英文词，带它后面跟着的标点和“和下一个词之间断开的强度”。
class AsrWord {
  AsrWord(this.text, this.start, this.end, {this.punct = '', this.breakAfter = 0});

  String text;
  double start;
  double end;

  /// 紧跟的标点（标点模型加的），没有为空。
  String punct;

  /// 和下一个词之间的断开强度：0 不断，1 停顿/逗号，2 句号/段落。
  int breakAfter;

  bool get isLatin => _latin.hasMatch(text);

  @override
  String toString() => 'AsrWord($text$punct $start–$end)';
}

const _segmentBreak = 2;
final _latin = RegExp(r'^[A-Za-z0-9.%+\-_]+$');
const _hardPunct = '。？！；?!;';
const _softPunct = '，、：,:';

/// 一段的 token → 词：拼回英文分片，算每个词的结束时间，再把标点对上去。
List<AsrWord> asrWords(AsrSegment seg) {
  final words = <AsrWord>[];
  String? pending;
  double pendingStart = 0;
  for (final t in seg.tokens) {
    var text = t.text.trim();
    if (text.isEmpty) continue;
    final cont = text.endsWith('@@');
    if (cont) text = text.substring(0, text.length - 2);
    if (pending != null) {
      pending += text;
      if (!cont) {
        words.add(AsrWord(pending, pendingStart, pendingStart));
        pending = null;
      }
      continue;
    }
    if (cont) {
      pending = text;
      pendingStart = t.start;
      continue;
    }
    words.add(AsrWord(text, t.start, t.start));
  }
  if (pending != null) words.add(AsrWord(pending, pendingStart, pendingStart));

  // 结束时间：下一个词开始；一个字最长算 0.6 秒（后面是停顿时不把停顿算进这个字）。
  for (var i = 0; i < words.length; i++) {
    final next = i + 1 < words.length ? words[i + 1].start : seg.end;
    words[i].end = math.max(words[i].start, math.min(next, words[i].start + 0.6));
  }
  // 段内的长停顿也算断开（标点模型没加标点时，至少按停顿断）。模型只给每个字的开始时间，
  // 停顿藏在“这个字到下一个字”的间隔里：间隔明显比平时长就是停顿。
  final typical = _typicalInterval(words);
  for (var i = 0; i + 1 < words.length; i++) {
    if (words[i + 1].start - words[i].start - typical >= 0.6) words[i].breakAfter = 1;
  }
  _attachPunctuation(words, seg.punctuated);
  return words;
}

/// 一段里相邻两个字开始时间的中位间隔（正常语速下一个字占多久）。
double _typicalInterval(List<AsrWord> ws) {
  // 字太少时中位数不可靠（两个字之间夹着停顿，中位数就是停顿本身），按正常语速一个字 0.25 秒算。
  if (ws.length < 4) return 0.25;
  final d = [for (var i = 1; i < ws.length; i++) ws[i].start - ws[i - 1].start]..sort();
  return d[d.length ~/ 2].clamp(0.1, 0.4);
}

bool _isPunct(String c) => _hardPunct.contains(c) || _softPunct.contains(c) || c == '…' || c == '.';

/// 把加过标点的文字逐字对回词上。文字对不上（标点模型改了字）时放弃这一段的标点，只按停顿断。
void _attachPunctuation(List<AsrWord> words, String punctuated) {
  if (punctuated.isEmpty || words.isEmpty) return;
  final found = List<String>.filled(words.length, '');
  var wi = 0, pos = 0;
  for (final rune in punctuated.runes) {
    final c = String.fromCharCode(rune);
    if (c.trim().isEmpty) continue;
    if (_isPunct(c) && !(c == '.' && wi < words.length && pos > 0)) {
      final target = pos == 0 ? wi - 1 : wi;
      if (target >= 0 && target < words.length) found[target] += c;
      continue;
    }
    if (wi >= words.length) return;
    final w = words[wi].text;
    if (pos >= w.length || c.toLowerCase() != w[pos].toLowerCase()) return;
    pos++;
    if (pos == w.length) {
      wi++;
      pos = 0;
    }
  }
  if (wi != words.length) return;
  for (var i = 0; i < words.length; i++) {
    final p = found[i];
    if (p.isEmpty) continue;
    words[i].punct = p.replaceAll('.', '');
    final strength = p.split('').any(_hardPunct.contains) ? 2 : (p.split('').any(_softPunct.contains) ? 1 : 0);
    words[i].breakAfter = math.max(words[i].breakAfter, strength);
  }
}

/// 显示宽度：汉字 1，数字和英文字母 0.5。
double displayWidth(String text) {
  var w = 0.0;
  for (final r in text.runes) {
    final c = String.fromCharCode(r);
    if (c.trim().isEmpty) {
      w += 0.5;
    } else if (r < 0x2E80) {
      w += 0.5;
    } else {
      w += 1;
    }
  }
  return w;
}

double _width(List<AsrWord> ws) {
  var w = 0.0;
  for (final (i, x) in ws.indexed) {
    w += displayWidth(x.text);
    if (i > 0 && (x.isLatin || ws[i - 1].isLatin)) w += 0.5;
  }
  return w;
}

/// 这些字和前一个字分不开（语气词、助词、量词前的数字…），不能作为新一行的开头。
const _noLineStart = {'的', '地', '得', '了', '着', '过', '们', '吗', '呢', '吧', '啊', '呀', '嘛', '啦', '呗', '么', '儿', '个', '些'};

/// 这些字后面必须接东西（介词、连词、程度词），不能作为一行的结尾。
const _noLineEnd = {
  '在',
  '把',
  '被',
  '对',
  '给',
  '和',
  '跟',
  '与',
  '从',
  '向',
  '往',
  '让',
  '比',
  '用',
  '的',
  '很',
  '最',
  '更',
  '太',
  '第',
  '每',
  '这',
  '那',
  '一',
  '两',
  '几',
  '哪',
};

/// 适合在它前面换行的字（连词、副词、介词开头的新短语）。
const _goodLineStart = {
  '和',
  '跟',
  '与',
  '再',
  '还',
  '就',
  '也',
  '都',
  '又',
  '才',
  '而',
  '但',
  '并',
  '或',
  '把',
  '被',
  '让',
  '从',
  '然',
  '所',
  '因',
  '如',
  '只',
  '先',
  '比',
  '像',
  '每',
  '最',
};

/// 适合在它后面换行的字（短语收尾的助词、语气词）。
const _goodLineEnd = {'的', '了', '着', '过', '们', '吧', '呢', '啊', '吗', '嘛', '呀', '后', '时', '里', '上', '中'};

/// 只能跟在前面的词后面、不能放在行首的词：“20 分钟|左右”“三天|以内”。
const _suffixWords = {'左右', '以上', '以下', '以内', '之内', '之间', '之后', '之前', '以后', '以前', '的话', '而已', '似的'};

/// [ws] 从第 [i] 个字起是不是一个只能跟在后面的词。
bool _startsWithSuffix(List<AsrWord> ws, int i) =>
    i + 1 < ws.length && !ws[i].isLatin && _suffixWords.contains(ws[i].text + ws[i + 1].text);

/// 话语启动词：太短时跟后面的句子合在一起，不单独成一行。
const _starters = {
  '那么',
  '所以',
  '然后',
  '但是',
  '而且',
  '因为',
  '其实',
  '你看',
  '比如',
  '如果',
  '就是',
  '首先',
  '最后',
  '接着',
  '同时',
  '另外',
  '当然',
  '哎',
  '嗯',
  '那',
  '好',
};

/// 断句：先按句号和段落分大句，大句里按逗号/停顿分小句；太长的小句在最合适的地方再切，太短的并进相邻的。
List<List<AsrWord>> splitAsrLines(List<AsrWord> words, [AsrLineOptions o = const AsrLineOptions()]) {
  if (words.isEmpty) return const [];
  // 1. 小句：逗号、停顿、句号处都分开。
  final clauses = <List<AsrWord>>[];
  var cur = <AsrWord>[];
  for (final (i, w) in words.indexed) {
    cur.add(w);
    // 停顿或逗号后面紧跟“左右”“以内”这类词时不分开（句号照分）。
    if (w.breakAfter == 1 && _startsWithSuffix(words, i + 1)) continue;
    if (w.breakAfter > 0) {
      clauses.add(cur);
      cur = <AsrWord>[];
    }
  }
  if (cur.isNotEmpty) clauses.add(cur);

  // 2. 太长的小句拆开。
  final pieces = <List<AsrWord>>[for (final c in clauses) ..._splitLong(c, o)];

  // 3. 合并：相邻两块加起来不超过理想长度、或是列举（顿号）且不超过上限、或其中一块太短，就并成一行；不跨句号。
  final lines = <List<AsrWord>>[];
  for (var i = 0; i < pieces.length; i++) {
    final piece = pieces[i];
    final next = i + 1 < pieces.length ? pieces[i + 1] : null;
    final isStarter = _starters.contains(piece.map((w) => w.text).join());
    // 话语启动词（“那么”“你看”）太短时跟后面走，不挂在前一句末尾。
    if (isStarter && next != null && piece.last.breakAfter < 2 && _width(piece) + _width(next) <= o.max) {
      pieces[i + 1] = [...piece, ...next];
      continue;
    }
    // 太短的一块：和前后哪边分得更开（标点更强、停顿更长）就接到另一边。
    if (_width(piece) < o.min && next != null && piece.last.breakAfter < 2 && _width(piece) + _width(next) <= o.max) {
      final before = lines.isEmpty ? 3 : lines.last.last.breakAfter;
      final after = piece.last.breakAfter;
      final gapBefore = lines.isEmpty ? 9.0 : piece.first.start - lines.last.last.end;
      final gapAfter = next.first.start - piece.last.end;
      if (before > after || before == after && gapBefore >= gapAfter) {
        pieces[i + 1] = [...piece, ...next];
        continue;
      }
    }
    if (lines.isNotEmpty && _canMerge(lines.last, piece, o)) {
      lines.last = [...lines.last, ...piece];
      continue;
    }
    lines.add(piece);
  }
  return lines;
}

bool _canMerge(List<AsrWord> a, List<AsrWord> b, AsrLineOptions o) {
  if (a.last.breakAfter >= 2) return false;
  final w = _width(a) + _width(b);
  if (w <= o.target) return true;
  if (w > o.max) return false;
  return a.last.punct.contains('、') || _width(a) < o.min || _width(b) < o.min;
}

/// 超过 [AsrLineOptions.max] 的小句在最合适的地方切成两半，递归到都不超长。
/// 合适的地方：两个字之间停顿最长、两边长度最接近理想长度；不能切在助词前、介词后、数字和英文中间。
List<List<AsrWord>> _splitLong(List<AsrWord> ws, AsrLineOptions o) {
  final total = _width(ws);
  if (total <= o.max || ws.length < 2) return [ws];
  // 两边都至少 [AsrLineOptions.min] 宽；实在切不出来再放宽到 2。
  return _splitAt(ws, o, o.min) ?? _splitAt(ws, o, 2) ?? [ws];
}

List<List<AsrWord>>? _splitAt(List<AsrWord> ws, AsrLineOptions o, double minSide) {
  var best = -1;
  var bestScore = double.negativeInfinity;
  final typical = _typicalInterval(ws);
  for (var i = 1; i < ws.length; i++) {
    final left = ws.sublist(0, i), right = ws.sublist(i);
    final lw = _width(left), rw = _width(right);
    if (lw < minSide || rw < minSide) continue;
    var score = 0.0;
    final gap = ws[i].start - ws[i - 1].start - typical;
    score += gap.clamp(0.0, 0.5) * 20; // 停顿越长越像自然断点
    score -= ((lw - o.target).abs() + (rw - o.target).abs()) * 0.6;
    if (lw > o.max) score -= (lw - o.max) * 2;
    if (rw > o.max) score -= (rw - o.max) * 2;
    if (_noLineStart.contains(ws[i].text)) score -= 8;
    // 比最长停顿的加分还重：说话人在“左右”前面顿了一下也不从这里换行。
    if (_startsWithSuffix(ws, i) || _startsWithSuffix(ws, i - 1)) score -= 14; // 也不把“左|右”拆开
    if (_noLineEnd.contains(ws[i - 1].text)) score -= 6;
    if (ws[i].isLatin && ws[i - 1].isLatin) score -= 4;
    if (_goodLineStart.contains(ws[i].text)) score += 4;
    if (_goodLineEnd.contains(ws[i - 1].text)) score += 4;
    // 数量词跟后面的名词不分开：“3 条|爆款”
    if (i >= 2 &&
        _isNumberWord(ws[i - 2].text) &&
        ws[i - 1].text.length == 1 &&
        !_goodLineEnd.contains(ws[i - 1].text)) {
      score -= 6;
    }
    if (_isNumberWord(ws[i - 1].text)) score -= 6;
    score -= _insideWord(ws, i);
    if (score > bestScore) {
      bestScore = score;
      best = i;
    }
  }
  if (best < 0) return null;
  return [..._splitLong(ws.sublist(0, best), o), ..._splitLong(ws.sublist(best), o)];
}

/// 从第 [i] 个字前面换行会不会把一个常用词切开（“时|候”“手|机”）：会的话返回要扣的分。
/// 前后两个字也各自能成词时（“在手|机上”的“在手”不是词，“的时|候”才是这种情况）扣得少一些。
double _insideWord(List<AsrWord> ws, int i) {
  String at(int k) => k >= 0 && k < ws.length && ws[k].text.length == 1 && !ws[k].isLatin ? ws[k].text : '\u0000';
  final a = at(i - 2), b = at(i - 1), c = at(i), d = at(i + 1);
  if (commonWords3.contains(a + b + c) || commonWords3.contains(b + c + d)) return 7;
  if (!commonWords2.contains(b + c)) return 0;
  return commonWords2.contains(a + b) && commonWords2.contains(c + d) ? 2 : 7;
}

bool _isNumberWord(String t) => RegExp(r'^[0-9.%万亿]+$').hasMatch(t) || RegExp(r'^[零一二两三四五六七八九十百千]+$').hasMatch(t);

/// 一行的文字：中文和数字、英文之间加空格；行内的逗号句号换成空格，顿号保留；行尾标点去掉。
/// 一句的带标点原文：每个字后面跟上标点模型加的标点，句末的也留着；英文单词之间留空格。
/// 一个标点都没有（没有标点模型）时返回 null。
final _fullWidthPunct = RegExp(r'[\u3000-\u303f\uff00-\uffef]');

String? asrLinePunctuated(List<AsrWord> line) {
  if (line.every((w) => w.punct.isEmpty)) return null;
  final b = StringBuffer();
  for (final (i, w) in line.indexed) {
    if (i > 0) {
      final prev = line[i - 1];
      // 中英文、数字之间空一格（和字幕一样）；前面是中文标点时不用空。
      if ((w.isLatin || prev.isLatin) && !_fullWidthPunct.hasMatch(prev.punct)) b.write(' ');
    }
    b
      ..write(w.text)
      ..write(w.punct);
  }
  final out = b.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  return out.isEmpty ? null : out;
}

String asrLineText(List<AsrWord> line) {
  final b = StringBuffer();
  for (final (i, w) in line.indexed) {
    if (i > 0) {
      final prev = line[i - 1];
      final p = prev.punct;
      if (p.contains('、')) {
        b.write('、');
      } else if (p.isNotEmpty && !p.contains('“') && !p.contains('”')) {
        b.write(' ');
      } else if (w.isLatin || prev.isLatin) {
        b.write(' ');
      }
    }
    b.write(w.text);
  }
  return b.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

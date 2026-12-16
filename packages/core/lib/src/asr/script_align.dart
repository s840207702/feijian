import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lpinyin/lpinyin.dart';

import 'asr_transcript.dart';
import 'number_format.dart';

/// 对稿校正：拿口播稿和识别结果逐字对齐，只改“明显是识别错了”的地方。
///
/// 原则（和作者的「中文口播精剪」一致）：说了什么以声音为准，稿子只用来改识别错字。
/// * 稿子上的字和识别出的字读音一样（或只差平翘舌、前后鼻音）→ 用稿子上的字（“店脑板”→“电脑版”）；
/// * 英文、数字的写法按稿子来（“deep seek”→“DeepSeek”）；
/// * 读音不一样 → 说明是临场改了说法，保留识别结果；
/// * 稿子里有、没说出口的不补；说了、稿子里没有的不删；
/// * 对得上的地方用稿子的标点断句（顿号、句号比标点模型准）。
/// 时间一律用识别结果的，不动。

/// 改了的一处。
class ScriptFix {
  const ScriptFix(this.time, this.from, this.to);

  /// 这处在原片里的时间（秒）。
  final double time;
  final String from;
  final String to;

  @override
  String toString() => '$from → $to';
}

class ScriptAlignment {
  const ScriptAlignment(this.words, this.fixes, this.coverage);

  /// 改好的词（时间不变）。
  final List<AsrWord> words;
  final List<ScriptFix> fixes;

  /// 识别结果里有多少（0～1）在稿子里找到了一模一样的字。太低说明稿子和这条视频对不上。
  final double coverage;
}

/// 稿子和视频对得上的最低比例；低于它就不改（多半是拿错了稿子）。
const kScriptMinCoverage = 0.5;

/// 口播稿原文 → 纯文字：去掉 Markdown 记号、SRT 的序号和时间行、【画面说明】。
String cleanScript(String raw) {
  final out = <String>[];
  for (var line in raw.replaceAll('\r', '').split('\n')) {
    line = line.trim();
    if (line.isEmpty) {
      out.add('');
      continue;
    }
    if (RegExp(r'^\d+$').hasMatch(line)) continue;
    if (RegExp(r'^\d{1,2}:\d{2}:\d{2}[,.]\d{1,3}\s*-->').hasMatch(line)) continue;
    if (RegExp(r'^(---+|===+|```.*)$').hasMatch(line)) continue;
    line = line.replaceFirst(RegExp(r'^(#{1,6}|>|[-*+]|\d+[.、)])\s+'), '');
    line = line.replaceAll(RegExp(r'\*\*|__|`'), '');
    line = line.replaceAllMapped(RegExp(r'\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!);
    line = line.replaceAll(RegExp(r'【[^】]*】|（(画面|镜头|字幕|BGM|音效|停顿|动作)[^）]*）'), '');
    if (line.trim().isNotEmpty) out.add(line.trim());
  }
  return out.join('\n').trim();
}

/// 用口播稿校正识别结果。[words] 是 [formatChineseNumbers] 之后的词。
ScriptAlignment alignScript(List<AsrWord> words, String script) {
  final scriptWords = formatChineseNumbers(scriptWordsOf(cleanScript(script)));
  if (words.isEmpty || scriptWords.isEmpty) return ScriptAlignment(words, const [], 0);
  _fromScript.clear();
  final a = _units(words), b = _units(scriptWords);
  final ops = _align(a, b);

  final equal = ops.where((o) => o.kind == _Kind.equal).length;
  final coverage = equal / a.length;
  if (coverage < kScriptMinCoverage) return ScriptAlignment(words, const [], coverage);

  final out = <AsrWord>[];
  final fixes = <ScriptFix>[];
  void keep(_Unit u) => out.addAll(words.sublist(u.from, u.to));

  var i = 0;
  while (i < ops.length) {
    final op = ops[i];
    if (op.kind == _Kind.equal) {
      final ua = a[op.a], ub = b[op.b];
      // 英文、数字：字母一样时写法按稿子来（大小写、空格）。
      final src = words.sublist(ua.from, ua.to), dst = scriptWords.sublist(ub.from, ub.to);
      if (ua.latin && _joined(src) != _joined(dst)) {
        out.addAll(retimeWords(dst, src));
        fixes.add(ScriptFix(src.first.start, _joined(src), _joined(dst)));
      } else {
        keep(ua);
      }
      // 下一个字在稿子里也紧挨着：这里有没有标点听稿子的。
      final contiguous = i + 1 < ops.length && ops[i + 1].kind == _Kind.equal && ua.to < words.length;
      _takePunct(out.last, scriptWords[ub.to - 1], next: contiguous ? words[ua.to] : null);
      i++;
      continue;
    }
    // 一处不一样的地方：到下一个一样的字为止。
    var j = i;
    while (j < ops.length && ops[j].kind != _Kind.equal) {
      j++;
    }
    final hunk = ops.sublist(i, j);
    final before = _equalRun(ops, i - 1, -1), after = _equalRun(ops, j, 1);
    final anchored = before >= 2 && after >= 2 || before + after >= 4;
    final ha = [
      for (final o in hunk)
        if (o.a >= 0) a[o.a],
    ];
    final hb = [
      for (final o in hunk)
        if (o.b >= 0) b[o.b],
    ];
    if (anchored && ha.isNotEmpty && hb.isNotEmpty && _termFix(ha, hb)) {
      // 英文名词：识别成了别的写法（“deep sick”“迪普西克”），整处换成稿子上的。
      final src = words.sublist(ha.first.from, ha.last.to), dst = scriptWords.sublist(hb.first.from, hb.last.to);
      out.addAll(retimeWords(dst, src));
      _takePunct(out.last, dst.last);
      fixes.add(ScriptFix(src.first.start, _joined(src), _joined(dst)));
    } else {
      for (final o in hunk) {
        if (o.a < 0) continue; // 稿子里有、没说的：不补
        final ua = a[o.a];
        if (o.b >= 0 && anchored && !ua.latin && !b[o.b].latin && _samePinyin(ua.key, b[o.b].key)) {
          // 同音字：用稿子上的。
          final w = words[ua.from], s = scriptWords[b[o.b].from];
          out.add(AsrWord(s.text, w.start, w.end, punct: w.punct, breakAfter: w.breakAfter));
          _takePunct(out.last, s);
          fixes.add(ScriptFix(w.start, w.text, s.text));
        } else {
          keep(ua); // 读音不一样，或稿子里没有：以说的为准
          // 稿子上没有的语气词（“困扰啊”“在哪儿”）：前一个字从稿子拿到的标点挪到它后面，不让它掉到下一行开头。
          if (o.b < 0 && out.length >= 2 && _particles.contains(out.last.text)) {
            final prev = out[out.length - 2], w = out.last;
            if (_fromScript.contains(prev)) {
              if (prev.breakAfter >= w.breakAfter) w.punct = prev.punct;
              w.breakAfter = math.max(w.breakAfter, prev.breakAfter);
              prev
                ..punct = ''
                ..breakAfter = 0;
              _fromScript.add(w);
            }
          }
        }
      }
    }
    i = j;
  }
  return ScriptAlignment(out, _mergeFixes(fixes), coverage);
}

/// 紧挨着的几处合成一处给人看（“店→电”“板→版”仍分开，但连着的“题识→提取”合起来）。
List<ScriptFix> _mergeFixes(List<ScriptFix> fixes) => fixes;

// ---------------------------------------------------------------------------
// 稿子 → 词
// ---------------------------------------------------------------------------

final _latinRun = RegExp(r'[A-Za-z0-9]+(?:[.\-_+][A-Za-z0-9]+)*%?');
final _cjk = RegExp(r'[㐀-鿿]');
const _hard = '。？！；?!;…';
const _soft = '，、：,:—';

/// 一段文字切成词：一个汉字一个词，英文数字连着的算一个词；标点记在前一个词上。时间用序号占位。
List<AsrWord> scriptWordsOf(String text) {
  final out = <AsrWord>[];
  var i = 0;
  void mark(String punct, int level) {
    if (out.isEmpty) return;
    final w = out.last;
    if (punct.isNotEmpty && !w.punct.contains(punct)) w.punct += punct;
    w.breakAfter = math.max(w.breakAfter, level);
  }

  while (i < text.length) {
    final m = _latinRun.matchAsPrefix(text, i);
    if (m != null) {
      out.add(AsrWord(m[0]!, out.length.toDouble(), out.length.toDouble()));
      i = m.end;
      continue;
    }
    final ch = text[i];
    if (_cjk.hasMatch(ch)) {
      out.add(AsrWord(ch, out.length.toDouble(), out.length.toDouble()));
    } else if (ch == '\n') {
      mark('', 2);
    } else if (_hard.contains(ch)) {
      mark(ch, 2);
    } else if (_soft.contains(ch)) {
      mark(ch, 1);
    }
    i++;
  }
  return out;
}

const _particles = {'啊', '呢', '吧', '呀', '嘛', '哦', '哈', '儿', '吗', '啦', '呗', '哎', '嗯'};

/// 标点是从稿子拿来的词（只在一次 [alignScript] 里用）。
final _fromScript = Set<AsrWord>.identity();

/// 对上的地方用稿子的标点。
/// * 稿子这里有标点：用稿子的（原来的断开是停顿造成的话保留）；
/// * 稿子这里没有标点、下一个字也紧挨着（[next] 不为空）：去掉标点模型加的标点，
///   只有说话时确实停了一下才留一个弱的断开。
void _takePunct(AsrWord w, AsrWord script, {AsrWord? next}) {
  if (script.breakAfter > 0) {
    final pause = w.punct.isEmpty ? w.breakAfter : 0;
    w.punct = script.punct;
    w.breakAfter = math.max(pause, script.breakAfter);
    _fromScript.add(w);
    return;
  }
  if (next == null || w.breakAfter == 0) return;
  final paused = next.start - w.start >= 0.8;
  w.punct = '';
  w.breakAfter = paused ? 1 : 0;
}

/// 把稿子上的几个词放到识别结果的这段时间里：按字数分时间，末尾的标点和断开沿用识别结果的。
List<AsrWord> retimeWords(List<AsrWord> script, List<AsrWord> asr) {
  final start = asr.first.start, end = asr.last.end;
  final total = script.fold(0, (n, w) => n + w.text.length);
  final out = <AsrWord>[];
  var done = 0;
  for (final w in script) {
    final s = start + (end - start) * done / total;
    done += w.text.length;
    out.add(AsrWord(w.text, s, start + (end - start) * done / total));
  }
  out.last
    ..punct = asr.last.punct
    ..breakAfter = asr.last.breakAfter;
  return out;
}

String _joined(List<AsrWord> ws) {
  final b = StringBuffer();
  for (final (i, w) in ws.indexed) {
    if (i > 0 && (w.isLatin || ws[i - 1].isLatin)) b.write(' ');
    b.write(w.text);
  }
  return b.toString();
}

// ---------------------------------------------------------------------------
// 对齐
// ---------------------------------------------------------------------------

/// 对齐的单位：一个汉字，或连着的一串英文数字（“deep seek v 4.1”和“DeepSeek V4.1”都是 deepseekv4.1）。
class _Unit {
  _Unit(this.key, this.from, this.to, this.latin);

  final String key;

  /// 对应的词的范围 [from, to)。
  final int from;
  final int to;
  final bool latin;
}

List<_Unit> _units(List<AsrWord> words) {
  final out = <_Unit>[];
  var i = 0;
  while (i < words.length) {
    if (!words[i].isLatin) {
      out.add(_Unit(words[i].text, i, i + 1, false));
      i++;
      continue;
    }
    var j = i + 1;
    while (j < words.length && words[j].isLatin && words[j - 1].breakAfter == 0) {
      j++;
    }
    final key = words.sublist(i, j).map((w) => w.text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9.%]'), '')).join();
    out.add(_Unit(key, i, j, true));
    i = j;
  }
  return out;
}

enum _Kind { equal, change, asrOnly, scriptOnly }

class _Op {
  const _Op(this.kind, this.a, this.b);

  final _Kind kind;

  /// 识别结果、稿子里的单位序号；没有的一边是 -1。
  final int a;
  final int b;
}

int _equalRun(List<_Op> ops, int from, int step) {
  var n = 0;
  for (var k = from; k >= 0 && k < ops.length && ops[k].kind == _Kind.equal; k += step) {
    n++;
  }
  return n;
}

/// 两边对齐。先找两边都只出现一次的连续 4 个字当路标，路标之间再逐字比（读音相同的字优先对在一起）。
List<_Op> _align(List<_Unit> a, List<_Unit> b) {
  const n = 4;
  Map<String, int> grams(List<_Unit> u) {
    final seen = <String, int>{};
    for (var i = 0; i + n <= u.length; i++) {
      final g = [for (var k = 0; k < n; k++) u[i + k].key].join('\u0001');
      seen[g] = seen.containsKey(g) ? -1 : i;
    }
    return seen;
  }

  final ga = grams(a), gb = grams(b);
  final pairs = <(int, int)>[];
  for (final e in ga.entries) {
    final j = gb[e.key];
    if (e.value >= 0 && j != null && j >= 0) pairs.add((e.value, j));
  }
  pairs.sort((x, y) => x.$1.compareTo(y.$1));
  // 最长的“两边顺序一致”的路标序列。
  final best = List<int>.filled(pairs.length, 1), prev = List<int>.filled(pairs.length, -1);
  var end = -1;
  for (var i = 0; i < pairs.length; i++) {
    for (var k = math.max(0, i - 400); k < i; k++) {
      if (pairs[k].$2 < pairs[i].$2 && best[k] + 1 > best[i]) {
        best[i] = best[k] + 1;
        prev[i] = k;
      }
    }
    if (end < 0 || best[i] > best[end]) end = i;
  }
  final anchors = <(int, int)>[];
  for (var k = end; k >= 0; k = prev[k]) {
    anchors.add(pairs[k]);
  }

  final ops = <_Op>[];
  var ia = 0, ib = 0;
  for (final (pa, pb) in anchors.reversed) {
    if (pa < ia || pb < ib) continue; // 和上一个路标重叠的部分已经对过了
    ops.addAll(_alignGap(a, b, ia, pa, ib, pb));
    for (var k = 0; k < n; k++) {
      ops.add(_Op(_Kind.equal, pa + k, pb + k));
    }
    ia = pa + n;
    ib = pb + n;
  }
  ops.addAll(_alignGap(a, b, ia, a.length, ib, b.length));
  return ops;
}

/// 两个路标之间逐字对齐。太大的一块（两边差得太多）不比了，当成各说各的。
List<_Op> _alignGap(List<_Unit> a, List<_Unit> b, int a0, int a1, int b0, int b1) {
  final n = a1 - a0, m = b1 - b0;
  if (n == 0 || m == 0 || n * m > 4000000) {
    return [
      for (var i = a0; i < a1; i++) _Op(_Kind.asrOnly, i, -1),
      for (var j = b0; j < b1; j++) _Op(_Kind.scriptOnly, -1, j),
    ];
  }
  // 代价：一样 0，同音 1，只在一边 2，不同音的替换 3。
  final w = m + 1;
  final cost = Int32List((n + 1) * w);
  for (var j = 1; j <= m; j++) {
    cost[j] = j * 2;
  }
  for (var i = 1; i <= n; i++) {
    cost[i * w] = i * 2;
    final ua = a[a0 + i - 1];
    for (var j = 1; j <= m; j++) {
      final ub = b[b0 + j - 1];
      final sub = cost[(i - 1) * w + j - 1] + _subCost(ua, ub);
      final del = cost[(i - 1) * w + j] + 2, ins = cost[i * w + j - 1] + 2;
      cost[i * w + j] = math.min(sub, math.min(del, ins));
    }
  }
  final rev = <_Op>[];
  var i = n, j = m;
  while (i > 0 || j > 0) {
    if (i > 0 && j > 0) {
      final c = _subCost(a[a0 + i - 1], b[b0 + j - 1]);
      if (cost[i * w + j] == cost[(i - 1) * w + j - 1] + c) {
        rev.add(_Op(c == 0 ? _Kind.equal : _Kind.change, a0 + i - 1, b0 + j - 1));
        i--;
        j--;
        continue;
      }
    }
    if (i > 0 && cost[i * w + j] == cost[(i - 1) * w + j] + 2) {
      rev.add(_Op(_Kind.asrOnly, a0 + i - 1, -1));
      i--;
    } else {
      rev.add(_Op(_Kind.scriptOnly, -1, b0 + j - 1));
      j--;
    }
  }
  return rev.reversed.toList();
}

int _subCost(_Unit x, _Unit y) {
  if (x.key == y.key) return 0;
  if (x.latin || y.latin) return x.latin && y.latin && spellingSimilarity(x.key, y.key) >= 0.6 ? 1 : 3;
  return _samePinyin(x.key, y.key) ? 1 : 3;
}

// ---------------------------------------------------------------------------
// 读音
// ---------------------------------------------------------------------------

final _pinyinCache = <String, String>{};

/// 一个汉字的读音（不带声调，平翘舌、前后鼻音、n/l 归成一样的）。
String loosePinyin(String ch) => _pinyinCache[ch] ??= () {
  var py = PinyinHelper.getPinyinE(ch, defPinyin: ch, format: PinyinFormat.WITHOUT_TONE).toLowerCase();
  py = py.replaceFirst(RegExp(r'^zh'), 'z').replaceFirst(RegExp(r'^ch'), 'c').replaceFirst(RegExp(r'^sh'), 's');
  py = py.replaceFirst(RegExp(r'^n'), 'l');
  py = py.replaceFirst(RegExp(r'(?<=[aei]n)g$'), '');
  return py;
}();

bool _samePinyin(String x, String y) =>
    x != y && _cjk.hasMatch(x) && _cjk.hasMatch(y) && loosePinyin(x) == loosePinyin(y);

/// 两个英文串有多像（0～1）。
double spellingSimilarity(String x, String y) {
  if (x.isEmpty || y.isEmpty) return 0;
  final prev = List<int>.generate(y.length + 1, (j) => j), cur = List<int>.filled(y.length + 1, 0);
  for (var i = 1; i <= x.length; i++) {
    cur[0] = i;
    for (var j = 1; j <= y.length; j++) {
      cur[j] = math.min(
        prev[j - 1] + (x.codeUnitAt(i - 1) == y.codeUnitAt(j - 1) ? 0 : 1),
        math.min(prev[j], cur[j - 1]) + 1,
      );
    }
    prev.setAll(0, cur);
  }
  return 1 - prev[y.length] / math.max(x.length, y.length);
}

/// 这一处是不是“英文名词识别成了别的写法”：稿子这边是一个英文词（前后可以带一两个汉字），
/// 识别这边是差不多的英文，或者是几个汉字（音译）。
bool _termFix(List<_Unit> asr, List<_Unit> script) {
  if (script.where((u) => u.latin).length != 1 || script.length > 3 || asr.length > 8) return false;
  final term = script.firstWhere((u) => u.latin).key;
  if (RegExp(r'^[0-9.%]+$').hasMatch(term)) return false; // 数字不同：说的和写的不是一个数，不改
  final heard = asr.where((u) => u.latin).map((u) => u.key).join();
  if (heard.isNotEmpty) return spellingSimilarity(heard, term) >= 0.6;
  return false;
}

import 'dart:convert';

import '../edit/transcript.dart';
import '../llm_message.dart';
import 'asr_transcript.dart';
import 'script_align.dart';

/// AI 校对：把识别出的字幕交给用户自己配置的模型，让它指出识别错字；每一条改动都要过一遍确定性的检查才生效。
///
/// 原则和对稿一样（作者的「中文口播精剪」）：声音决定说了什么，模型只改“明显是识别错了”的字，
/// 不润色、不改成书面语、不补没说的话、不删说了的话。模型说不准的就不改。
/// 只发送文字（逐句字幕和口播稿），不发送声音和画面。

/// 模型提的一条改动：第 [line] 句里的 [from] 改成 [to]。
class ProofreadFix {
  const ProofreadFix({required this.line, required this.from, required this.to, this.why = ''});

  final int line;
  final String from;
  final String to;
  final String why;

  @override
  String toString() => '[$line] $from → $to';
}

/// 一次最多交给模型多少句（太长模型容易漏、也容易超出长度）。
const kProofreadBatchLines = 150;

const _system = '''你是中文口播视频的字幕校对。下面是语音识别出来的逐句字幕，每句前面有编号。请找出识别错的字，交回改动清单。

必须遵守：
1. 说了什么以声音为准。你只改“语音识别听错了”的地方：同音或近音的错字（“店脑板”应为“电脑版”、“他”应为“它”、“的/得/地”）、被拆开或写错的英文和产品名（“deep sike”应为“DeepSeek”、“a i”应为“AI”）、被识别成汉字的专有名词。
2. 不润色、不改写、不改成书面语。口语、重复、语气词（啊、呢、吧、儿）、不通顺但确实这么说的话，都原样保留。
3. 不补没说的话，不删说了的话。改动前后读起来的音节数应当一样（英文和产品名除外）。
4. 数字不改。不要把汉字数字换成阿拉伯数字，也不要反过来。
5. 不加、不删、不换标点和空格，不调整断句。
6. 拿不准的不改。宁可漏掉，也不要把对的改错。
7. 有口播稿时：稿子只用来确认哪个字是对的。说的和稿子不一样（临场改了说法）时，以说的为准，不要按稿子改。
8. 有“常用词”时：这些是这位作者常说的专有名词，字幕里读音相近的写法多半是它们识别错了。

只回 JSON，不要解释，格式：
{"fixes": [{"line": 12, "from": "店脑板", "to": "电脑版", "why": "产品形态，同音"}]}
- line 是句子编号；from 必须是那一句里原样出现的一小段（尽量短，只包住要改的字）；to 是改成什么；why 用几个字说明依据。
- 没有要改的就回 {"fixes": []}。''';

/// 交给模型的消息。[lines] 是这一批要校对的句子；[script] 是口播稿（选填）；[terms] 是常用词（选填）。
List<LlmMessage> proofreadMessages(List<TranscriptLine> lines, {String? script, List<String> terms = const []}) {
  final user = StringBuffer();
  if (terms.isNotEmpty) user.writeln('【常用词】\n${terms.join('、')}\n');
  if (script != null && script.trim().isNotEmpty) user.writeln('【口播稿】\n${script.trim()}\n');
  user.writeln('【字幕】');
  for (final l in lines) {
    user.writeln('[${l.no}] ${l.text}');
  }
  return [const LlmMessage('system', _system), LlmMessage('user', user.toString().trimRight())];
}

/// 解析模型的回答。回答里夹着说明文字、代码块记号时取其中的 JSON；格式不对抛出 [FormatException]。
List<ProofreadFix> parseProofread(String raw) {
  final start = raw.indexOf('{'), end = raw.lastIndexOf('}');
  if (start < 0 || end <= start) throw const FormatException('模型没有按格式回答');
  final Object? json;
  try {
    json = jsonDecode(raw.substring(start, end + 1));
  } on FormatException {
    throw const FormatException('模型没有按格式回答');
  }
  if (json is! Map || json['fixes'] is! List) throw const FormatException('模型没有按格式回答');
  final out = <ProofreadFix>[];
  for (final f in (json['fixes'] as List).whereType<Map>()) {
    final line = f['line'] is int ? f['line'] as int : int.tryParse('${f['line']}');
    final from = f['from'], to = f['to'];
    if (line == null || from is! String || to is! String) continue;
    out.add(ProofreadFix(line: line, from: from.trim(), to: to.trim(), why: '${f['why'] ?? ''}'.trim()));
  }
  return out;
}

/// 一条没被采用的改动和原因。
class RejectedFix {
  const RejectedFix(this.fix, this.reason);

  final ProofreadFix fix;
  final String reason;
}

class ProofreadOutcome {
  const ProofreadOutcome(this.transcript, this.applied, this.rejected);

  /// 改好的逐字稿（时间不变）。
  final Transcript transcript;
  final List<ScriptFix> applied;
  final List<RejectedFix> rejected;
}

final _cjkChar = RegExp(r'[㐀-鿿]');
final _digit = RegExp(r'[0-9]');
final _latinChar = RegExp(r'[A-Za-z]');

/// 去掉空格和标点，只留字。
String _compact(String s) =>
    s.split('').where((c) => _cjkChar.hasMatch(c) || RegExp(r'[A-Za-z0-9.%]').hasMatch(c)).join();

int _cjkCount(String s) => _cjkChar.allMatches(s).length;

/// 这条改动能不能用；不能用返回原因。
String? _check(ProofreadFix f, TranscriptLine? line, String scriptCompact) {
  if (line == null) return '没有这一句';
  if (f.from.isEmpty || f.to.isEmpty) return '不能删字或凭空加字';
  if (!line.text.contains(f.from)) return '这一句里没有“${f.from}”';
  final from = _compact(f.from), to = _compact(f.to);
  if (from.isEmpty || to.isEmpty) return '只改了标点或空格';
  if (from == to) return '只改了标点或空格';
  if (_cjkCount(f.from) > 8 || f.from.length > 24) return '改动太长，像是改写';
  final inScript = scriptCompact.isNotEmpty && scriptCompact.contains(to.toLowerCase());
  // 数字：说的是哪个数以声音为准。
  final fromDigits = _digit.allMatches(from).map((m) => m[0]).join(),
      toDigits = _digit.allMatches(to).map((m) => m[0]).join();
  if (fromDigits != toDigits && !inScript) return '改了数字';
  final latin = _latinChar.hasMatch(from) || _latinChar.hasMatch(to);
  if (!latin) {
    // 纯中文：音节数要一样（稿子里原样有这个词时放宽一个字，例如多识别出一个字）。
    final diff = (_cjkCount(from) - _cjkCount(to)).abs();
    if (diff > (inScript ? 1 : 0)) return '字数变了，像是改写';
  } else if (to.length > 32) {
    return '改动太长，像是改写';
  }
  return null;
}

/// 把模型的改动用到逐字稿上：逐条检查，通过的才改；每个字的时间不动。
/// [script] 是口播稿（有的话，稿子里原样出现的词可以放宽字数限制）。
ProofreadOutcome applyProofread(Transcript t, List<ProofreadFix> fixes, {String? script}) {
  final scriptCompact = script == null ? '' : _compact(script).toLowerCase();
  final lines = [...t.lines];
  final applied = <ScriptFix>[];
  final rejected = <RejectedFix>[];
  for (final f in fixes) {
    final index = f.line - 1;
    final line = index >= 0 && index < lines.length ? lines[index] : null;
    final problem = _check(f, line, scriptCompact);
    if (problem != null) {
      rejected.add(RejectedFix(f, problem));
      continue;
    }
    final words = _replaceWords(line!, f);
    if (words == null) {
      rejected.add(RejectedFix(f, '改动没落在完整的字上'));
      continue;
    }
    lines[index] = TranscriptLine(
      no: line.no,
      start: line.start,
      end: line.end,
      text: line.text.replaceFirst(f.from, f.to),
      words: words.$1,
    );
    applied.add(ScriptFix(words.$2, f.from, f.to));
  }
  return ProofreadOutcome(Transcript(lines, duration: t.duration), applied, rejected);
}

/// 在这一句的逐字时间里找到 [ProofreadFix.from] 对应的那几个字，换成新的；返回新的字和这处的时间。
/// 没有逐字时间的句子只改文字。对不上完整的字返回 null。
(List<TranscriptWord>, double)? _replaceWords(TranscriptLine line, ProofreadFix f) {
  if (line.words.isEmpty) return (const [], line.start);
  // 每个字（词）在“去掉空格标点的整句”里的起止位置。
  final bounds = <(int, int)>[];
  final buffer = StringBuffer();
  for (final w in line.words) {
    final c = _compact(w.text);
    bounds.add((buffer.length, buffer.length + c.length));
    buffer.write(c);
  }
  final whole = buffer.toString();
  // 这是这一句里第几次出现（和文字替换的那一次对上）。
  final before = _compact(line.text.substring(0, line.text.indexOf(f.from)));
  final at = whole.indexOf(_compact(f.from), before.length);
  if (at < 0) return null;
  final end = at + _compact(f.from).length;
  final first = bounds.indexWhere((b) => b.$1 == at), last = bounds.indexWhere((b) => b.$2 == end);
  if (first < 0 || last < first) return null;
  final old = line.words.sublist(first, last + 1);
  final fresh = scriptWordsOf(f.to);
  if (fresh.isEmpty) return null;
  final List<TranscriptWord> replaced;
  if (fresh.length == old.length) {
    // 字数一样：一个换一个，时间原样。
    replaced = [for (final (i, w) in old.indexed) TranscriptWord(w.start, w.end, fresh[i].text)];
  } else {
    final src = [for (final w in old) AsrWord(w.text, w.start, w.end)];
    replaced = [for (final w in retimeWords(fresh, src)) TranscriptWord(w.start, w.end, w.text)];
  }
  return ([...line.words.sublist(0, first), ...replaced, ...line.words.sublist(last + 1)], old.first.start);
}

/// “校对记录.txt”的内容：识别完自动改了哪些字，按来源分段；什么都没改返回 null。
String? proofreadRecord({
  List<ScriptFix> wordFixes = const [],
  List<ScriptFix> scriptFixes = const [],
  String? scriptName,
  List<ScriptFix> aiFixes = const [],
  String? aiModel,
}) {
  final out = <String>[];
  void section(String title, List<ScriptFix> fixes) {
    if (fixes.isEmpty) return;
    out.addAll([title, '', for (final f in fixes) '${clock(f.time)}  ${f.from} → ${f.to}', '']);
  }

  section('按常用词纠正表改了 ${wordFixes.length} 处：', wordFixes);
  section(
    '按口播稿${scriptName == null ? '' : '《$scriptName》'}改了 ${scriptFixes.length} 处识别错字（读音相同、或英文数字写法不同的地方；说的和稿子不一样的没有动）：',
    scriptFixes,
  );
  section('AI 校对${aiModel == null ? '' : '（$aiModel）'}改了 ${aiFixes.length} 处：', aiFixes);
  return out.isEmpty ? null : out.join('\n');
}

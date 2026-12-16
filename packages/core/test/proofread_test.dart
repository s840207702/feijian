import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

List<AsrWord> _words(String text) {
  final ws = scriptWordsOf(text);
  for (final (i, w) in ws.indexed) {
    w
      ..start = i * 0.2
      ..end = i * 0.2 + 0.2;
  }
  return ws;
}

Transcript _transcript(List<String> lines) {
  final out = <TranscriptLine>[];
  var t = 0.0;
  for (final text in lines) {
    final ws = [for (final w in scriptWordsOf(text)) TranscriptWord(t += 0.2, t + 0.2, w.text)];
    out.add(TranscriptLine(no: out.length + 1, start: ws.first.start, end: ws.last.end, text: text, words: ws));
  }
  return Transcript(out, duration: t + 1);
}

void main() {
  group('常用词纠正表', () {
    test('解析：等号、箭头、几种错法、只写一个词', () {
      final t = parseWordTable('分剪、飞剪=非剪\n辉哥 → 非哥\n豆包电脑版\n# 注释\n他=它\n=空\n');
      expect(t.corrections, {'分剪': '非剪', '飞剪': '非剪', '辉哥': '非哥'}, reason: '单个字的规则不收');
      expect(t.terms, ['非剪', '非哥', '豆包电脑版', '它']);
      expect(parseWordTable('').isEmpty, isTrue);
    });

    test('替换：时间不动，标点留在最后一个字上，记下改了哪些', () {
      final (out, fixes) = applyCorrections(_words('大家好，我是辉哥。今天用分剪'), parseWordTable('辉哥=非哥\n分剪=非剪').corrections);
      expect(out.map((w) => w.text + w.punct).join(), '大家好，我是非哥。今天用非剪');
      expect(out[5].start, closeTo(1.0, 1e-9));
      expect(out[6].breakAfter, 2);
      expect(fixes.map((f) => '${f.from}→${f.to}'), ['辉哥→非哥', '分剪→非剪']);
      expect(fixes.first.time, closeTo(1.0, 1e-9));
    });

    test('英文：不分大小写、几个单词拼起来；不从单词中间切；隔着标点不算一个词', () {
      final rules = parseWordTable('deep sike=DeepSeek\ncap cut=CapCut\n手机=首级').corrections;
      final (out, fixes) = applyCorrections(_words('用 Deep Sike 和 capcuts，手，机'), rules);
      expect(out.map((w) => w.text).toList(), ['用', 'DeepSeek', '和', 'capcuts', '手', '机']);
      expect(out[1].end - out[1].start, closeTo(0.4, 1e-9), reason: '占原来两个词的时间');
      expect(fixes.single.from, 'Deep Sike');
    });

    test('长的写法优先；字数变了也行', () {
      final (out, _) = applyCorrections(_words('打开豆包店脑板看'), {'店脑': '电脑', '豆包店脑板': '豆包电脑版 App'});
      expect(out.map((w) => w.text).join(' '), '打 开 豆 包 电 脑 版 App 看');
    });

    test('识别时用上：transcriptFromAsr 按表替换并回报', () {
      List<ScriptFix>? got;
      final t = transcriptFromAsr(
        [
          const AsrSegment(
            start: 0,
            end: 2,
            punctuated: '我是辉哥。',
            tokens: [AsrToken('我', 0), AsrToken('是', 0.3), AsrToken('辉', 0.6), AsrToken('哥', 0.9)],
          ),
        ],
        duration: 2,
        corrections: {'辉哥': '非哥'},
        onCorrected: (f) => got = f,
      );
      expect(t.lines.single.text, '我是非哥');
      expect(t.lines.single.words.map((w) => w.text).join(), '我是非哥');
      expect(got!.single.to, '非哥');
    });
  });

  group('AI 校对', () {
    test('提示词：带编号的字幕，口播稿和常用词选填', () {
      final t = _transcript(['大家好', '我是辉哥']);
      final m = proofreadMessages(t.lines, script: ' 大家好，我是非哥。 ', terms: ['非剪', '非哥']);
      expect(m.first.role, 'system');
      expect(m.first.content, contains('拿不准的不改'));
      expect(m.last.content, '【常用词】\n非剪、非哥\n\n【口播稿】\n大家好，我是非哥。\n\n【字幕】\n[1] 大家好\n[2] 我是辉哥');
      expect(proofreadMessages(t.lines).last.content, '【字幕】\n[1] 大家好\n[2] 我是辉哥');
    });

    test('解析：夹着代码块记号和说明也认；格式不对报错；缺字段的条目跳过', () {
      final fixes = parseProofread(
        '好的：\n```json\n{"fixes":[{"line":"2","from":"辉哥","to":"非哥","why":"人名"},{"line":3}]}\n```',
      );
      expect(fixes.single.line, 2);
      expect(fixes.single.why, '人名');
      expect(parseProofread('{"fixes": []}'), isEmpty);
      expect(() => parseProofread('我觉得没有问题'), throwsFormatException);
      expect(() => parseProofread('{"result": 1}'), throwsFormatException);
    });

    test('采用：同音错字、英文写法；每个字的时间不动', () {
      final t = _transcript(['然后打开豆包店脑板', '用 deep sike v 4.1 做的很好']);
      final r = applyProofread(t, const [
        ProofreadFix(line: 1, from: '店脑板', to: '电脑版'),
        ProofreadFix(line: 2, from: 'deep sike v 4.1', to: 'DeepSeek V4.1'),
        ProofreadFix(line: 2, from: '的', to: '得'),
      ]);
      expect(r.rejected, isEmpty);
      expect(r.transcript.lines.map((l) => l.text), ['然后打开豆包电脑版', '用 DeepSeek V4.1 做得很好']);
      final before = t.lines.first.words, after = r.transcript.lines.first.words;
      expect(after.map((w) => w.text).join(), '然后打开豆包电脑版');
      expect([for (final w in after) w.start], [for (final w in before) w.start]);
      final w2 = r.transcript.lines[1].words;
      expect(w2.map((w) => w.text).toList(), ['用', 'DeepSeek', 'V4.1', '做', '得', '很', '好']);
      expect(w2[1].start, t.lines[1].words[1].start);
      expect(w2[2].end, closeTo(t.lines[1].words[4].end, 1e-9));
      expect(r.applied.map((f) => f.to), ['电脑版', 'DeepSeek V4.1', '得']);
      expect(r.transcript.duration, t.duration);
    });

    test('不采用：改写、增删、改数字、只动标点、对不上原文', () {
      final t = _transcript(['这个东西我觉得吧挺好用的', '一共花了三百块，大概 20 分钟']);
      final r = applyProofread(t, const [
        ProofreadFix(line: 1, from: '我觉得吧挺好用的', to: '我认为非常好用'),
        ProofreadFix(line: 1, from: '吧', to: ''),
        ProofreadFix(line: 1, from: '东西', to: '好东西'),
        ProofreadFix(line: 2, from: '20', to: '30'),
        ProofreadFix(line: 2, from: '三百块，', to: '三百块。'),
        ProofreadFix(line: 2, from: '五百', to: '三百'),
        ProofreadFix(line: 9, from: '好', to: '号'),
        ProofreadFix(line: 2, from: '一共花了三百块大概二十分钟左右', to: '总共花费三百元大约二十分钟上下'),
      ]);
      expect(r.applied, isEmpty);
      expect(r.rejected.map((x) => x.reason), [
        '字数变了，像是改写',
        '不能删字或凭空加字',
        '字数变了，像是改写',
        '改了数字',
        '只改了标点或空格',
        '这一句里没有“五百”',
        '没有这一句',
        '这一句里没有“一共花了三百块大概二十分钟左右”',
      ]);
      expect(r.transcript.lines.map((l) => l.text), t.lines.map((l) => l.text));
    });

    test('口播稿里原样有的词：字数差一个字也可以', () {
      final t = _transcript(['打开飞一剪看看']);
      const fix = ProofreadFix(line: 1, from: '飞一剪', to: '非剪');
      expect(applyProofread(t, const [fix]).applied, isEmpty);
      final r = applyProofread(t, const [fix], script: '打开非剪，看看。');
      expect(r.transcript.lines.single.text, '打开非剪看看');
      expect(r.transcript.lines.single.words.map((w) => w.text).join(), '打开非剪看看');
      expect(r.transcript.lines.single.words[3].end, closeTo(t.lines.single.words[4].end, 1e-9));
    });

    test('没有逐字时间的句子只改文字；同一句里改两处', () {
      final t = Transcript(const [TranscriptLine(no: 1, start: 0, end: 2, text: '他说他的店脑坏了')], duration: 2);
      final r = applyProofread(t, const [
        ProofreadFix(line: 1, from: '店脑', to: '电脑'),
        ProofreadFix(line: 1, from: '说他', to: '说她'),
      ]);
      expect(r.transcript.lines.single.text, '他说她的电脑坏了');
      expect(r.applied, hasLength(2));
    });
  });
}

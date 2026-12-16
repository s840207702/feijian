import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

/// 按字造一段识别结果：每个 token 0.2 秒，[gaps] 里给出某个 token 之前额外的停顿（秒）。
AsrSegment seg(List<String> tokens, {double start = 0, String punctuated = '', Map<int, double> gaps = const {}}) {
  var t = start;
  final out = <AsrToken>[];
  for (final (i, tok) in tokens.indexed) {
    t += gaps[i] ?? 0;
    out.add(AsrToken(tok, t));
    t += 0.2;
  }
  return AsrSegment(start: start, end: t, tokens: out, punctuated: punctuated);
}

List<String> chars(String s) => s.split('');

String numbers(String text) {
  final ws = [for (final (i, c) in chars(text).indexed) AsrWord(c, i * 0.2, i * 0.2 + 0.2)];
  return asrLineText(formatChineseNumbers(ws));
}

void main() {
  group('英文分片和标点', () {
    test('de@@ ep 拼成 deep，标点对回字上', () {
      final ws = asrWords(seg(['像', 'de@@', 'ep', 'si@@', 'ke', '模', '型'], punctuated: '像deep sike模型，'));
      expect(ws.map((w) => w.text), ['像', 'deep', 'sike', '模', '型']);
      expect(ws.last.punct, '，');
      expect(ws.last.breakAfter, 1);
    });

    test('标点模型改了字时放弃标点，不报错', () {
      final ws = asrWords(seg(chars('你好世界'), punctuated: '你好，地球。'));
      expect(ws.every((w) => w.punct.isEmpty), isTrue);
    });

    test('一个字最长算 0.6 秒，后面的停顿不算进去', () {
      final ws = asrWords(seg(chars('好的'), gaps: {1: 2.0}));
      expect(ws.first.end, closeTo(0.6, 1e-9));
      expect(ws.first.breakAfter, 1); // 段内长停顿也断开
    });
  });

  group('数字转写（保守）', () {
    test('带十百千万的数量', () {
      expect(numbers('工作二十分钟左右'), '工作 20 分钟左右');
      expect(numbers('获得一千六百赞'), '获得 1600 赞');
      expect(numbers('有三十四个镜头'), '有 34 个镜头');
      expect(numbers('三十万播放'), '30万播放');
      expect(numbers('两百块'), '200 块');
    });

    test('单个数字只在量词前转，一和两不转', () {
      expect(numbers('八条视频'), '8 条视频');
      expect(numbers('下两周六条选题'), '下两周 6 条选题');
      expect(numbers('一条条翻视频'), '一条条翻视频');
      expect(numbers('演示一下'), '演示一下');
      expect(numbers('放在一个文件夹里'), '放在一个文件夹里');
      expect(numbers('星期三再说'), '星期三再说');
      expect(numbers('第三期'), '第三期');
    });

    test('成语、约数、固定说法不转', () {
      expect(numbers('十分重要'), '十分重要');
      expect(numbers('十分钟'), '10 分钟');
      expect(numbers('千万别这样'), '千万别这样');
      expect(numbers('万一出错'), '万一出错');
      expect(numbers('三心二意'), '三心二意');
      expect(numbers('十几个人'), '十几个人');
      expect(numbers('二三十个'), '二三十个');
      expect(numbers('二十多个'), '二十多个');
      expect(numbers('一五一十'), '一五一十');
    });

    test('年份、百分数、版本号', () {
      expect(numbers('二零二五年'), '2025 年');
      expect(numbers('涨了百分之三十'), '涨了 30%');
      expect(numbers('三点半见'), '3 点半见');
      final ws = [AsrWord('v', 0, 0.2), for (final c in chars('四点一')) AsrWord(c, 0.2, 0.4)];
      expect(asrLineText(formatChineseNumbers(ws)), 'v 4.1');
    });

    test('合并后的数字用第一个字的开始、最后一个字的结束时间', () {
      final ws = formatChineseNumbers([
        AsrWord('二', 1.0, 1.2),
        AsrWord('十', 1.2, 1.4, punct: '，', breakAfter: 1),
        AsrWord('条', 1.4, 1.6),
      ]);
      expect(ws.first.text, '20');
      expect(ws.first.start, 1.0);
      expect(ws.first.end, 1.4);
      expect(ws.first.breakAfter, 1);
    });
  });

  group('断句', () {
    test('按标点分句，行尾不留标点，中英文之间加空格', () {
      final t = transcriptFromAsr([
        seg(chars('这是豆包工作二十分钟左右') + chars('给我跑出来的一套对标拆解'), punctuated: '这是豆包工作二十分钟左右，给我跑出来的一套对标拆解。'),
      ], duration: 10);
      expect(t.lines.map((l) => l.text), ['这是豆包工作 20 分钟左右', '给我跑出来的一套对标拆解']);
      expect(t.lines.first.words.map((w) => w.text).join(), '这是豆包工作20分钟左右');
    });

    test('另存一份带标点的原文（拆解用）：句末标点也留着；没有标点模型时为空；存档读回不丢', () {
      final t = transcriptFromAsr([
        seg(chars('这是豆包工作二十分钟左右') + chars('给我跑出来的一套对标拆解'), punctuated: '这是豆包工作二十分钟左右，给我跑出来的一套对标拆解。'),
      ], duration: 10);
      expect(t.lines.map((l) => l.fullText), ['这是豆包工作 20 分钟左右，', '给我跑出来的一套对标拆解。']);
      final back = Transcript.fromJson(t.toJson())!;
      expect(back.lines.map((l) => l.fullText), t.lines.map((l) => l.fullText));
      final none = transcriptFromAsr([seg(chars('没有标点'))], duration: 3);
      expect(none.lines.single.punctuated, isNull);
      expect(none.lines.single.fullText, '没有标点');
      final en = transcriptFromAsr([
        seg(['用', 'de@@', 'ep', 'si@@', 'ke', '模', '型'], punctuated: '用deep sike模型。'),
      ], duration: 3);
      expect(en.lines.single.fullText, '用 deep sike 模型。');
    });

    test('没有标点的长句在停顿处切开，不切在助词前', () {
      final text = '拆完了还是说不清人家到底赢在哪儿自己下一条拍什么也没个头绪';
      final t = transcriptFromAsr([
        seg(chars(text), gaps: {text.indexOf('自'): 0.35}),
      ], duration: 20);
      expect(t.lines.length, greaterThan(1));
      for (final l in t.lines) {
        expect(displayWidth(l.text), lessThanOrEqualTo(14));
        expect(l.text.startsWith('的') || l.text.startsWith('了'), isFalse);
      }
      expect(t.lines.any((l) => l.text.startsWith('自己下一条')), isTrue);
    });

    test('太短的话语启动词并到后一句，太短的尾巴并到前一句', () {
      final t = transcriptFromAsr([
        seg(chars('那么') + chars('今天我们来聊聊剪辑') + chars('好吗'), punctuated: '那么，今天我们来聊聊剪辑，好吗？'),
      ], duration: 10);
      expect(t.lines.map((l) => l.text), ['那么 今天我们来聊聊剪辑 好吗']);
    });

    test('“左右”“以内”不放在行首：前面有停顿或逗号也跟着上一行', () {
      final text = '这是豆包工作二十分钟左右给我跑出来的一套对标拆解';
      final t = transcriptFromAsr([
        seg(chars(text), gaps: {text.indexOf('左'): 0.9}),
      ], duration: 10);
      expect(t.lines.map((l) => l.text), ['这是豆包工作 20 分钟左右', '给我跑出来的一套对标拆解']);
      final t2 = transcriptFromAsr([seg(chars('三天以内给你答复可以吗'), punctuated: '三天，以内给你答复，可以吗？')], duration: 10);
      expect(t2.lines.map((l) => l.text), ['3 天 以内给你答复 可以吗']);
    });

    test('列举保留顿号', () {
      final t = transcriptFromAsr([seg(chars('分镜表拍摄清单发布文案'), punctuated: '分镜表、拍摄清单、发布文案。')], duration: 10);
      expect(t.lines.map((l) => l.text), ['分镜表、拍摄清单、发布文案']);
    });

    test('不同段之间一定断开；字幕显示到下一句开始', () {
      final t = transcriptFromAsr([
        seg(chars('第一段话说完了'), punctuated: '第一段话说完了'),
        seg(chars('第二段话'), start: 2.0),
      ], duration: 4);
      expect(t.lines.map((l) => l.text), ['第一段话说完了', '第二段话']);
      final subs = subtitleLinesFromTranscript(t);
      expect(subs.first.end, t.lines[1].start);
      expect(subs.last.end, closeTo(t.lines.last.end + 0.3, 1e-9));
    });
  });
}

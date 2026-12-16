import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

/// 每个 token 0.2 秒。
AsrSegment seg(List<String> tokens, {double start = 0, String punctuated = ''}) {
  var t = start;
  final out = <AsrToken>[];
  for (final tok in tokens) {
    out.add(AsrToken(tok, t));
    t += 0.2;
  }
  return AsrSegment(start: start, end: t, tokens: out, punctuated: punctuated);
}

List<String> chars(String s) => s.split('');

({Transcript transcript, ScriptAlignment alignment}) run(List<String> tokens, String script, {String punctuated = ''}) {
  late ScriptAlignment alignment;
  final t = transcriptFromAsr(
    [seg(tokens, punctuated: punctuated)],
    duration: 60,
    script: script,
    onAligned: (a) => alignment = a,
  );
  return (transcript: t, alignment: alignment);
}

void main() {
  group('对稿校正', () {
    test('同音的错字按稿子改，时间不动', () {
      final r = run(chars('然后打开豆包店脑板切换到新出的工作台'), '然后打开豆包电脑版，切换到新出的工作台。');
      expect(r.transcript.lines.map((l) => l.text), ['然后打开豆包电脑版', '切换到新出的工作台']);
      expect(r.alignment.fixes.map((f) => '$f'), ['店 → 电', '板 → 版']);
      expect(r.alignment.fixes.first.time, closeTo(6 * 0.2, 1e-9));
      final w = r.transcript.lines.first.words[6];
      expect(w.text, '电');
      expect(w.start, closeTo(1.2, 1e-9));
    });

    test('平翘舌、前后鼻音也算同音', () {
      final r = run(chars('今天我们来聊聊怎么做帐号的增长'), '今天我们来聊聊怎么做账号的增长');
      expect(r.alignment.fixes.map((f) => '$f'), ['帐 → 账']);
      final r2 = run(chars('这个方法真的很心鲜大家可以试一试'), '这个方法真的很新鲜，大家可以试一试');
      expect(r2.alignment.fixes.map((f) => '$f'), ['心 → 新']);
    });

    test('临场改了说法（读音不同）、多说的话保留；稿子里没说的不补', () {
      final r = run(chars('做账号的人应该都有这个困扰啊想学别人的爆款不过这个方法很费时间'), '做账号的应该都有这个困扰：想学别人的爆款，一条条翻视频。但是这个方法很费时间。');
      final text = r.transcript.lines.map((l) => l.text).join('|');
      expect(text, contains('做账号的人应该'), reason: '多说的“人”保留');
      expect(text, contains('困扰啊|想学别人的爆款'), reason: '多说的语气词留在这一行末尾，稿子的冒号挪到它后面');
      expect(text, contains('不过这个方法'), reason: '说的是“不过”，稿子写“但是”：以说的为准');
      expect(text.contains('翻视频'), isFalse, reason: '没说的不补');
      expect(r.alignment.fixes, isEmpty);
    });

    test('英文和数字的写法按稿子来', () {
      final r = run([
        ...chars('像'),
        'de@@',
        'ep',
        'sike',
        'v',
        ...chars('四点一'),
        'flash',
        ...chars('这类模型推出了限时优惠里面有'),
        'a',
        'i',
        ...chars('的内容'),
      ], '像 DeepSeek V4.1 Flash 这类模型推出了限时优惠，里面有 AI 的内容。');
      expect(r.transcript.lines.map((l) => l.text).join('|'), '像 DeepSeek V4.1 Flash|这类模型推出了限时优惠|里面有 AI 的内容');
      expect(r.alignment.fixes.map((f) => '$f'), ['deep sike v 4.1 flash → DeepSeek V4.1 Flash', 'a i → AI']);
      final words = r.transcript.lines.first.words;
      expect(words.map((w) => w.text), ['像', 'DeepSeek', 'V4.1', 'Flash']);
      expect(words[1].start, closeTo(0.2, 1e-9));
      expect(words.last.end, lessThanOrEqualTo(r.transcript.lines[1].start + 1e-9));
    });

    test('说的数字和稿子不一样：不改', () {
      final r = run(chars('新用户赠三十天免费体验套餐老用户签到得额度'), '新用户赠 20 天免费体验套餐，老用户签到得额度。');
      expect(r.transcript.lines.first.text, '新用户赠 30 天免费体验套餐');
      expect(r.alignment.fixes, isEmpty);
    });

    test('稿子的标点比标点模型准：顿号保留，多出来的逗号去掉', () {
      final r = run(
        chars('挑三条爆款三条普通款再找一位同类的博主拆两条'),
        '挑 3 条爆款、3 条普通款，再找一位同类的博主拆 2 条。',
        punctuated: '挑三条、爆款、三条普通款，再找一位同类的博主，拆两条。',
      );
      expect(r.transcript.lines.map((l) => l.text), ['挑 3 条爆款、3 条普通款', '再找一位同类的博主拆两条']);
    });

    test('拿错了稿子（对不上）：什么都不改', () {
      final r = run(chars('今天我们来聊聊怎么做帐号'), '春眠不觉晓，处处闻啼鸟。夜来风雨声，花落知多少。');
      expect(r.alignment.coverage, lessThan(kScriptMinCoverage));
      expect(r.alignment.fixes, isEmpty);
      expect(r.transcript.lines.single.text, '今天我们来聊聊怎么做帐号');
    });

    test('稿子里的 Markdown 记号、SRT 序号和时间、画面说明不算正文', () {
      expect(cleanScript('# 标题\n\n- **第一句**话\n> 引用 [链接](https://a.b)\n【画面：切到录屏】第二句（停顿一下）话'), '标题\n\n第一句话\n引用 链接\n第二句话');
      expect(
        cleanScript('1\n00:00:00,182 --> 00:00:01,964\n这是豆包工作\n\n2\n00:00:01,964 --> 00:00:03,927\n给我跑出来'),
        '这是豆包工作\n\n给我跑出来',
      );
    });
  });

  group('断句不切开常用词', () {
    test('“时候”“手机”不从中间换行', () {
      final t = transcriptFromAsr([seg(chars('想修改也可以直接在手机上发指令我们能看到电脑端是同步在进行的'))], duration: 30);
      final text = t.lines.map((l) => l.text).join('|');
      expect(text.contains('手|机'), isFalse, reason: text);
      final t2 = transcriptFromAsr([seg(chars('他不管找第二个博主的时候还挺有意思啊它先点进一个号'))], duration: 30);
      expect(t2.lines.map((l) => l.text).join('|').contains('时|候'), isFalse);
    });
  });
}

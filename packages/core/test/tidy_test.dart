import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'native_path.dart';

const dl = '/u/Downloads';

/// 指纹：前 [ones] 位是 1。
Uint8List fp(int ones, {int shift = 0}) {
  final b = Uint8List(32);
  for (var i = shift; i < shift + ones && i < 256; i++) {
    b[i >> 3] |= 1 << (i & 7);
  }
  return b;
}

TidyFile f(
  String name, {
  String root = dl,
  String? dir,
  required DateTime at,
  int w = 1080,
  int h = 1920,
  double dur = 0,
  double? speech,
  String? camera,
  String? quick,
  String? full,
  List<Uint8List>? prints,
}) => TidyFile(
  path: p.join(dir ?? root, name),
  root: root,
  size: 1000,
  added: at,
  width: w,
  height: h,
  duration: dur,
  speech: speech,
  camera: camera,
  quick: quick,
  prints: prints ?? const [],
)..full = full ?? quick; // 没特别说的：快速指纹一样就当整个文件也一样（真副本）

final t0 = DateTime(2026, 12, 7, 19, 12);

void main() {
  group('认类型', () {
    test('口播、成片、录屏、截图、实拍、照片、图片、素材', () {
      expect(f('你入坑的第一本小说.mov', at: t0, dur: 44, speech: 0.75).kind, TidyKind.talk);
      expect(f('非哥工具箱 6.0 上线了.mp4', at: t0, w: 1280, h: 720, dur: 287, speech: 0.95).kind, TidyKind.finished);
      expect(f('竖屏口播视频制作.mp4', at: t0, w: 720, h: 1280, dur: 10, speech: 0.72).kind, TidyKind.talk);
      expect(
        f('ScreenRecording_12-07-2026 20-04-17_1.MP4', at: t0, w: 1290, h: 2796, dur: 11).kind,
        TidyKind.screenRec,
      );
      expect(f('截屏 2026-12-07 19.56.59.png', at: t0, w: 1290, h: 2796).kind, TidyKind.screenshot);
      expect(f('IMG_3596.PNG', at: t0, w: 1290, h: 2796).kind, TidyKind.screenshot);
      expect(f('IMG_3689.MOV', at: t0, dur: 16, speech: 0.02, camera: 'iPhone 15 Pro Max').kind, TidyKind.footage);
      expect(f('IMG_3681.JPG', at: t0, w: 4284, h: 5712, camera: 'iPhone 15 Pro Max').kind, TidyKind.photo);
      expect(f('IMG_3608.JPG', at: t0, w: 1026, h: 1641).kind, TidyKind.image);
      expect(f('视频-cc8c552100-4E670D.mp4', at: t0, w: 1280, h: 720, dur: 5, speech: 0.1).kind, TidyKind.clip);
      expect(f('配乐.wav', at: t0, dur: 136).kind, TidyKind.audio);
    });

    test('不是视频、照片、录音的不管；传到一半的不算', () {
      expect(tidyMediaOf('a.dmg'), isNull);
      expect(tidyMediaOf('a.csv'), isNull);
      expect(tidyMediaOf('a.HEIC'), TidyMedia.photo);
      expect(tidyIgnored('a.mov.download'), isTrue);
      expect(tidyIgnored('.DS_Store'), isTrue);
      expect(tidyIgnored('a.mov'), isFalse);
    });
  });

  group('分批', () {
    test('隔 1 小时以上切开；下载和桌面分开；子文件夹里的不算；最近的在前', () {
      final files = [
        f('a.mov', at: t0),
        f('b.png', at: t0.add(const Duration(minutes: 45))),
        f('c.png', at: t0.add(const Duration(minutes: 52))),
        f('d.mov', at: t0.add(const Duration(hours: 3))),
        f('e.mp4', root: '/u/Desktop', at: t0.add(const Duration(minutes: 10))),
        f('x.mp4', dir: '$dl/豆包素材/账号2', at: t0.add(const Duration(minutes: 5))),
      ];
      final b = tidyBatches(files);
      expect(b.map((x) => x.files.map((y) => y.name).join(',')), ['d.mov', 'a.mov,b.png,c.png', 'e.mp4']);
      expect(files.last.loose, isFalse);
    });
  });

  group('重复和很像', () {
    test('整个文件一样才是同一个；画面一样、时长一样的只算很像；不像的不配', () {
      final a = f('magic_video_1-4.mp4', at: t0, dur: 15, quick: 'q1', prints: [fp(10), fp(100), fp(200)]);
      final b = f('magic_video_1-5.mp4', at: t0, dur: 15, quick: 'q1', prints: [fp(10), fp(100), fp(200)]);
      final c = f('x.mp4', at: t0, dur: 15, quick: 'q2', prints: [fp(12), fp(103), fp(202)]);
      final c2 = f('x2.mp4', at: t0, dur: 15, quick: 'q5', prints: [fp(16), fp(106), fp(207)]);
      final d = f('y.mp4', at: t0, dur: 15, quick: 'q3', prints: [fp(30), fp(120), fp(220)]);
      final e = f('z.mp4', at: t0, dur: 15, quick: 'q4', prints: [fp(10, shift: 100), fp(100, shift: 120), fp(200)]);
      expect(tidySame(a, b), isTrue);
      expect(tidySame(a, c), isFalse); // 画面一样，可能换了配音（审查 R02）
      expect(tidyAlike(a, c), isNotNull);
      expect(tidySame(a, c2), isFalse);
      expect(tidyAlike(a, c2), 6);
      expect(tidySame(a, d), isFalse);
      expect(tidyAlike(a, d), 20);
      expect(tidyAlike(a, e), isNull);
    });

    test('大小、头尾都一样但中间不一样（换了配音、改了一帧）的不算一模一样，不进待删', () {
      final a = f('口播.mp4', at: t0, dur: 12, quick: 'q', full: 'x', prints: [fp(10), fp(100), fp(200)]);
      final b = f('口播 配音2.mp4', at: t0, dur: 12, quick: 'q', full: 'y', prints: [fp(10), fp(100), fp(200)]);
      final c = f('口播 2.mp4', at: t0, dur: 12, quick: 'q', prints: [fp(10), fp(100), fp(200)])..full = null;
      expect(tidySame(a, b), isFalse);
      expect(tidySame(a, c), isFalse, reason: '没比过整个文件的不算');
      final plan = tidyPlan(TidyBatch([a, b]), [a, b]);
      expect(plan.dups, isEmpty);
      expect(plan.pairs.single.keep, isNull);
      expect(plan.trashed, isEmpty);
    });

    test('一批里一模一样的：留原名的，“ 2”那份进待删', () {
      final copy = f('IMG_4001 2.JPG', at: t0, w: 1600, h: 1200, quick: 'a', prints: [fp(100)]);
      final orig = f(
        'IMG_4001.JPG',
        at: t0.add(const Duration(seconds: 1)),
        w: 1600,
        h: 1200,
        quick: 'a',
        prints: [fp(100)],
      );
      final plan = tidyPlan(TidyBatch([copy, orig]), [copy, orig]);
      expect(plan.dups.single.file, same(copy));
      expect(plan.kept.single, same(orig));
    });

    test('图片只有文件一样才算重复；画面一样的算很像，你挑', () {
      final a = f('截屏 2026-12-01 11.06.49.png', at: t0, w: 1290, h: 2796, quick: 'a', prints: [fp(100)]);
      final b = f('截屏 2026-12-01 11.09.31.png', at: t0, w: 1290, h: 2796, quick: 'b', prints: [fp(100)]);
      final c = f('IMG_3607.JPG', at: t0, w: 1290, h: 2796, quick: 'a', prints: [fp(100)]);
      expect(tidySame(a, b), isFalse);
      expect(tidyAlike(a, b), 0);
      expect(tidySame(a, c), isTrue);
    });

    test('时长差太多的不算重复', () {
      final a = f('p.mov', at: t0, dur: 85, prints: [fp(10), fp(100), fp(200)]);
      final b = f('p 2.mov', at: t0, dur: 67, prints: [fp(10), fp(100), fp(200)]);
      expect(tidySame(a, b), isFalse);
      expect(tidyAlike(a, b), isNull);
    });

    test('方案：和你建好的文件夹里一样的进待删，很像的默认两个都留、你挑', () {
      final kept = f('视频_01.mp4', dir: '$dl/团子素材', at: t0, dur: 10, quick: 'k');
      final copy = f('magic_video_1-3.mp4', at: t0.add(const Duration(minutes: 1)), dur: 10, quick: 'k');
      final s1 = f(
        '截屏 2026-12-01 11.06.49.png',
        at: t0.add(const Duration(minutes: 2)),
        w: 1290,
        h: 2796,
        prints: [fp(100)],
      );
      final s2 = f(
        '截屏 2026-12-01 11.09.31.png',
        at: t0.add(const Duration(minutes: 5)),
        w: 1290,
        h: 2796,
        prints: [fp(118)],
      );
      final batch = tidyBatches([copy, s1, s2]).single;
      final plan = tidyPlan(batch, [kept, copy, s1, s2]);
      expect(plan.dups.single.file, same(copy));
      expect(plan.dups.single.same, same(kept));
      expect(plan.pairs.single.keep, isNull);
      expect(plan.trashed.map((x) => x.name), ['magic_video_1-3.mp4']);
      expect(plan.kept.length, 2);
      plan.pairs.single.keep = s2; // 你点了留后来那张
      expect(plan.trashed.map((x) => x.name), ['magic_video_1-3.mp4', '截屏 2026-12-01 11.06.49.png']);
      expect(plan.kept.map((x) => x.name), ['截屏 2026-12-01 11.09.31.png']);
    });
  });

  group('起名', () {
    test('原名里有意思的字留着，IMG_、乱码、截屏这种去掉', () {
      expect(tidyTitle('你入坑的第一本小说是哪本 还记得吗.mov'), '你入坑的第一本小说是哪本 还记得吗');
      expect(tidyTitle('就在刚刚，非哥工具箱全新的 6.0 版本上线了。….mov'), '就在刚刚，非哥工具箱全新的 6.0 版本上线了');
      expect(tidyTitle('我做了一个提词器，拍完就能发 口播最累的两件事：对着镜头背词.mp4'), '我做了一个提词器，拍完就能发 口播最累的两件事');
      expect(tidyTitle('这个提高视频画质清晰度的项目 2.mov'), '这个提高视频画质清晰度的项目');
      expect(tidyTitle('竖屏口播视频制作 (1).mp4'), '竖屏口播视频制作');
      for (final junk in [
        'IMG_3689.MOV',
        'ScreenRecording_12-07-2026 20-04-17_1.MP4',
        '截屏 2026-12-07 19.56.59.png',
        '063E403B-3FB1-4F32-AA6D-A1D132F267AD.MOV',
        '9971dac9e172bbfe217ac2890dfda8282defecdcda01ee71705de6308e5467fd.mp4',
        'FR71BPG5v4syeFzZNXdAtQ.mp4',
        '视频-cc8c552100-4E670D.mp4',
        'magic_video_1-4.mp4',
        'B09.png',
        'DJI_0032.MP4',
      ]) {
        expect(tidyTitle(junk), '', reason: junk);
      }
    });

    test('一批的默认文件夹名和新名字；重名加序号', () {
      final a = f('就在刚刚，非哥工具箱全新的 6.0 版本上线了。….mov', at: t0, dur: 444, speech: 0.8);
      final b = f('截屏 2026-12-07 19.56.59.png', at: t0.add(const Duration(minutes: 45)), w: 1290, h: 2796);
      final c = f('截屏 2026-12-07 19.58.57.png', at: t0.add(const Duration(minutes: 47)), w: 1290, h: 2796);
      final d = f(
        'ScreenRecording_12-07-2026 20-04-17_1.MP4',
        at: t0.add(const Duration(minutes: 52)),
        w: 1290,
        h: 2796,
        dur: 11,
      );
      final plan = tidyPlan(tidyBatches([a, b, c, d]).single, [a, b, c, d]);
      expect(plan.folder, '12-07 晚上');
      expect(plan.names.values, ['口播 01 就在刚刚，非哥工具箱全新的 6.0 版本上线了.mov', '截图 01.png', '截图 02.png', '录屏 01.mp4']);
      final taken = {native('/u/Downloads/整理/12-07 晚上/截图 01.png')};
      final moves = tidyMoves(plan, native('/u/Downloads/整理'), exists: taken.contains);
      expect(moves.map((m) => p.basename(m.to)), [
        '口播 01 就在刚刚，非哥工具箱全新的 6.0 版本上线了.mov',
        '截图 01 2.png',
        '截图 02.png',
        '录屏 01.mp4',
      ]);
    });

    test('待删的重名：只差大小写的也算同一个位置，后一个加序号', () {
      final a = f('Clip.mp4', at: t0, quick: 'a')..full = 'a';
      final b = f('clip.mp4', at: t0.add(const Duration(minutes: 1)), quick: 'b')..full = 'b';
      final plan = TidyPlan(batch: TidyBatch([a, b]), folder: '测试', dups: [TidyDup(a, a), TidyDup(b, b)]);
      final moves = tidyMoves(plan, native('/u/整理'), exists: (_) => false);
      expect(moves.map((m) => p.basename(m.to)), ['Clip.mp4', 'clip 2.mp4']);
    });

    test('文件夹名：开头结尾的点和空格去掉；和待删撞名时换一个', () {
      for (final s in ['待删', ' 待删 ', '.待删', '待删.', '待删. . ', '..待删..', '待删/']) {
        expect(tidyCleanFolder(s), '待删 2', reason: s);
      }
      expect(tidyCleanFolder('待删除的素材'), '待删除的素材');
      expect(tidyCleanFolder('6.0 上线.'), '6.0 上线');
      expect(tidyCleanFolder(' . '), '');
      expect(parseTidyAdvice('{"folder":"待删"}')!.folder, '待删 2', reason: 'AI 起的名也一样');
    });

    test('非剪正在写的临时文件不算', () => expect(tidyIgnored('${writingPrefix}a1b2.mp4'), isTrue));

    test('文件夹名去掉不能用的字', () {
      expect(tidyCleanFolder('工具箱/6.0:上线?'), '工具箱 6.0 上线');
      expect(tidyDayPart(DateTime(2026, 1, 1, 5)), '凌晨');
      expect(tidyDayPart(DateTime(2026, 1, 1, 12)), '中午');
    });
  });

  group('AI 复核', () {
    test('提示词只有文字；回答能解析，放进方案只认这批里有的文件', () {
      final a = f('这个提高视频画质清晰度的项目.mov', at: t0, dur: 85, speech: 0.75);
      final b = f('这个提高视频画质清晰度的项目 2.mov', at: t0.add(const Duration(minutes: 5)), dur: 67, speech: 0.75);
      final plan = tidyPlan(tidyBatches([a, b]).single, [a, b]);
      final (_, user) = tidyReviewPrompt(plan);
      expect(user, contains('这个提高视频画质清晰度的项目 2.mov | 口播'));
      expect(user, contains('说话占比 75%'));
      final advice = parseTidyAdvice('''好的：```json
{"folder":"画质增强/项目口播","notes":["同一段口播录了两遍"],
 "pairs":[{"a":"这个提高视频画质清晰度的项目.mov","b":"这个提高视频画质清晰度的项目 2.mov","keep":"这个提高视频画质清晰度的项目 2.mov","why":"第二遍短 18 秒"},
          {"a":"不存在.mov","b":"这个提高视频画质清晰度的项目.mov"}],
 "kinds":[{"file":"这个提高视频画质清晰度的项目.mov","kind":"成片"},{"file":"x","kind":"乱写"}]}
```''')!;
      tidyApplyAdvice(plan, advice);
      expect(plan.folder, '画质增强 项目口播');
      expect(plan.folderFromAi, isTrue);
      expect(plan.notes, ['同一段口播录了两遍']);
      expect(plan.pairs.single.keep, isNull, reason: 'AI 说留哪个只写进理由，还是你点');
      expect(plan.pairs.single.why, '第二遍短 18 秒（AI 建议留 这个提高视频画质清晰度的项目 2.mov）');
      expect(plan.kindOf(a), TidyKind.finished);
      expect(plan.kept, hasLength(2));
    });

    test('按内容起名：提示词带上听到的、画面上的字；AI 起的标题接在类型和序号后面', () {
      final talk = f('IMG_4021.MOV', at: t0, dur: 95, speech: 0.8)..heard = '哈喽大家好，今天带你们去成都最火的一家火锅店，排队两小时';
      final shot = f('IMG_4022.PNG', at: t0.add(const Duration(minutes: 1)), w: 1179, h: 2556)
        ..seen = ['9:41', '美团', '订单详情', '小龙坎火锅（春熙路店）', '手机 138 1234 5678', '人均 128'];
      final plan = tidyPlan(TidyBatch([talk, shot]), [talk, shot]);
      final (_, user) = tidyReviewPrompt(plan);
      expect(user, contains('IMG_4021.MOV | 口播'));
      expect(user, contains('听到：哈喽大家好，今天带你们去成都最火的一家火锅店'));
      expect(user, contains('画面上的字：9:41 / 美团 / 订单详情 / 小龙坎火锅（春熙路店）'));
      expect(user, contains('手机 *********** / 人均 128'), reason: '长数字遮掉，短的（价钱、时间）照留');
      expect(user, isNot(contains('5678')));
      expect(user, contains('"titles"'));
      // 没接 AI：口播按听到的第一句有内容的话起名，截图没有可用的就只有类型和序号。
      expect(p.basenameWithoutExtension(plan.names[talk.path]!), '口播 01 今天带你们去成都最火的一家火锅店');
      expect(p.basenameWithoutExtension(plan.names[shot.path]!), '截图 01');
      final advice = parseTidyAdvice(
        '{"folder":"成都火锅店探店","titles":[{"file":"IMG_4021.MOV","title":"火锅店开场"},'
        '{"file":"IMG_4022.PNG","title":"美团订单/小龙坎"},{"file":"不存在.png","title":"x"},{"file":"IMG_4021.MOV"}]}',
      )!;
      expect(advice.titles['IMG_4021.MOV'], '火锅店开场');
      expect(advice.titles['IMG_4022.PNG'], '美团订单 小龙坎', reason: '斜杠不能进文件名');
      expect(advice.titles.containsKey('不存在.png'), isTrue, reason: '解析时都留着，放进方案时只认这批里有的');
      tidyApplyAdvice(plan, advice);
      expect(p.basename(plan.names[talk.path]!), '口播 01 火锅店开场.mov');
      expect(p.basename(plan.names[shot.path]!), '截图 01 美团订单 小龙坎.png');
    });

    test('听到的起名：跳过开场白，去掉“今天聊一聊”这类引子；原名有意思的照用原名', () {
      expect(tidyHeardTitle('大家好，我是飞哥。今天聊一聊怎么给口播视频补录？以前说错一句'), '怎么给口播视频补录');
      expect(tidyHeardTitle('哈喽宝子们，这家火锅店真的绝了'), '这家火锅店真的绝了');
      expect(tidyHeardTitle('嗯，啊'), '');
      // 光一个“聊”“说”“讲”打头的不是引子；“我是”只在短句里算开场白；“欢迎”在句子中间不算。
      expect(tidyHeardTitle('聊天记录怎么导出到电脑上'), '聊天记录怎么导出到电脑上');
      expect(tidyHeardTitle('说明书第三页写错了'), '说明书第三页写错了');
      expect(tidyHeardTitle('我是怎么一个月涨粉一万的'), '我是怎么一个月涨粉一万的');
      expect(tidyHeardTitle('这家店在本地很受欢迎'), '这家店在本地很受欢迎');
      expect(tidyHeardTitle('好，我们来说一下三脚架怎么选'), '三脚架怎么选');
      expect(tidyHeardTitle('聊聊三脚架怎么选'), '三脚架怎么选');
      // 识别出的逗号把话断碎了：接上（本机识别的真实输出）。
      expect(tidyHeardTitle('hello，大家好，，今天带你们去成都，最火的一家火锅店，，排队排了两个小时'), '今天带你们去成都最火的一家火锅店');
      expect(tidyHeardTitle('下期想做一个 300，块钱以内的提瓷器横屏，，先把这几个牌子记一下。'), '下期想做一个 300块钱以内的提');
      expect(tidyHeardTitle('这个提词器拍完就能发，一个人也能日更'), '这个提词器拍完就能发', reason: '接上就超 16 个字，不接');
      expect(tidyHeardTitle(null), '');
      expect(tidyHeardTitle('这杯咖啡才3.5元'), '这杯咖啡才3.5元', reason: '点不当成扩展名');
      expect(tidyTitle('新录音 12.m4a'), '', reason: '录音机的默认名没说内容');
      expect(tidyTitle('New Recording 3.m4a'), '');
      expect(tidyTitle('Screenshot 2.png'), '', reason: '去掉序号后只剩前缀');
      expect(tidyTitle('截图(1).png'), '');
      final named = f('提词器开箱.mov', at: t0, dur: 40, speech: 0.9)..heard = '这个提词器拍完就能发';
      final plan = tidyPlan(TidyBatch([named]), [named]);
      expect(p.basename(plan.names[named.path]!), '口播 01 提词器开箱.mov');
    });

    test('脚本挑出的一对，AI 只补理由，留哪个不改', () {
      final a = f('magic_video_1.mp4', at: t0, dur: 6, quick: 'a', prints: [fp(10), fp(100), fp(200)]);
      final b = f(
        'magic_video_2.mp4',
        at: t0.add(const Duration(minutes: 1)),
        dur: 6,
        quick: 'b',
        prints: [fp(20), fp(110), fp(210)],
      );
      final plan = tidyPlan(TidyBatch([a, b]), [a, b]);
      expect(plan.pairs.single.keep, isNull);
      plan.pairs.single.keep = b; // 你已经点了留 b
      tidyApplyAdvice(
        plan,
        const TidyAdvice(pairs: [('magic_video_2.mp4', 'magic_video_1.mp4', 'magic_video_1.mp4', '第一条更完整')]),
      );
      expect(plan.pairs, hasLength(1));
      expect(plan.pairs.single.why, '第一条更完整');
      expect(plan.pairs.single.keep, same(b));
    });

    test('乱回的解析不了', () {
      expect(parseTidyAdvice('不知道'), isNull);
      expect(parseTidyAdvice('{"folder": 3}')!.folder, isNull);
    });
  });

  test('画面指纹', () {
    final gray = Uint8List(17 * 16);
    for (var y = 0; y < 16; y++) {
      for (var x = 0; x < 17; x++) {
        gray[y * 17 + x] = x * 10; // 每行从暗到亮：每一位都是 1
      }
    }
    expect(tidyDistance(tidyPrint(gray), fp(256)), 0);
    expect(
      tidyProbeArgs('/a.mov', duration: 10, outs: ['/o0', '/o1', '/o2'], pcm: '/p'),
      containsAllInOrder(['-ss', '5.000', '-i', '/a.mov']),
    );
    expect(tidyProbeArgs('/a.jpg', duration: 0, outs: ['/o0']).where((x) => x == '-i').length, 1);
  });
}

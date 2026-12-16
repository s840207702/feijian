import 'dart:io';

import 'package:feijian/src/features/review/review_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑审片的过程：审 → 勾选 → 修好另存 → 再审；没下载识别模型时口播那项写“没查”，别的照常。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late ReviewController c;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('review_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    c = ReviewController(
      EngineService.withExecutor(executor),
      outputBase: () => desktop,
      models: AsrModels(root: p.join(tmp.path, 'no-models')),
      workDir: Directory(p.join(tmp.path, 'work')),
    );
  });

  tearDown(() async {
    c.dispose();
    await tmp.delete(recursive: true);
  });

  Future<String> make(String name, List<String> args) async {
    final out = p.join(tmp.path, 'in', name);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run(['-y', '-loglevel', 'error', ...args, out]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  test(
    '审、勾选、修好另存、再审',
    () async {
      final loud = await make('太响.mp4', [
        '-filter_complex',
        'color=black:s=720x1280:r=30:d=1[a];testsrc2=s=720x1280:r=30:d=7[b];[a][b]concat=n=2:v=1:a=0[v];'
            "sine=f=440:d=8,volume='if(gte(t,1),8,0)':eval=frame[au]",
        '-map', '[v]', '-map', '[au]', //
        '-c:v', 'libx264', '-crf', '16', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
        '-metadata', 'comment=vid:v0200fg10000dboi2onog65uu06p7li0',
      ]);
      final clean = await make('干净.mp4', [
        '-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30:d=6', //
        '-f', 'lavfi', '-i', 'sine=f=1000:d=6,volume=1.6',
        '-c:v', 'libx264', '-crf', '16', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest',
      ]);
      final files = await ReviewController.collect([p.dirname(loud)]);
      expect(files.map(p.basename), unorderedEquals(['太响.mp4', '干净.mp4']));

      await c.review([loud, clean]);
      expect(c.phase, ReviewPhase.reviewed);
      final a = c.items.firstWhere((i) => i.path == loud), b = c.items.firstWhere((i) => i.path == clean);
      expect(
        a.issues.map((i) => i.kind),
        containsAll([ReviewKind.loud, ReviewKind.headBlack, ReviewKind.platformMark]),
      );
      expect(b.issues.where((i) => i.level != ReviewLevel.info), isEmpty);
      expect(c.missingModel, isTrue, reason: '没下载识别模型，口播没查');
      expect(a.words, ReviewWords.noModel);

      // 不勾“剪掉开头黑屏”：修好的长度不变。
      final before = c.fixCount;
      c.toggle(a, ReviewKind.headBlack);
      expect(c.fixCount, before - 1);

      await c.fix();
      expect(c.phase, ReviewPhase.fixed);
      expect(a.fixError, isNull);
      expect(b.output, isNull, reason: '没问题的不另存');
      expect(p.basename(a.output!), '太响_审过.mp4');
      expect(File(loud).existsSync(), isTrue, reason: '原视频不动');
      final probe = await executor.probe(a.output!);
      expect(probe.tags.containsKey('comment'), isFalse);
      expect(probe.duration!.inMilliseconds, closeTo(8000, 200));
      // 再审：声音、编号修好了，没勾的黑屏还在。
      final after = a.after!.map((i) => i.kind);
      expect(after, isNot(contains(ReviewKind.loud)));
      expect(after, isNot(contains(ReviewKind.platformMark)));
      expect(after, contains(ReviewKind.headBlack));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('“不算”的词记下来，以后不再报', () async {
    expect(ReviewController.ignored, isEmpty);
    await c.ignore('最好');
    await c.ignore(' 第一 ');
    expect(ReviewController.ignored, {'最好', '第一'});
  });
}

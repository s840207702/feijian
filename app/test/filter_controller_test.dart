import 'dart:io';

import 'package:feijian/src/features/filter/filter_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/local_asr.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑过滤：先找停顿（scan），再按模式剪（run）。视频/音频去静音、静音太少时不剪、没有音轨、批量保持目录结构、取消。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String export;

  /// 存放位置（页面上是和转换、觅音共用的那个）。
  late String place;
  late FilterController controller;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('filter_controller_test');
    export = place = p.join(tmp.path, '过滤结果');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    controller = FilterController(
      EngineService.withExecutor(executor),
      now: () => DateTime(2026, 11, 29, 23, 45, 10),
      workDir: Directory(p.join(tmp.path, 'work'))..createSync(),
      outputBase: () => place,
    );
  });

  /// 找停顿再剪（页面上中间是面板选模式）。
  Future<FilterOutcome> go(List<String> files, {FilterMode mode = FilterMode.refined}) async =>
      controller.run((await controller.scan(files))!, mode);

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  /// 6 秒：0~1.5 有声，1.5~3 静音，3~4.5 有声，4.5~5.2 静音，5.2~6 有声。
  const silences = "between(t,1.5,3)+between(t,4.5,5.2)";

  Future<String> media(
    String rel, {
    bool video = true,
    bool audio = true,
    String mute = silences,
    double seconds = 6,
  }) async {
    final out = p.join(tmp.path, 'in', rel);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      if (video) ...['-f', 'lavfi', '-i', 'testsrc=s=320x240:r=25:d=$seconds'],
      if (audio) ...['-f', 'lavfi', '-i', "sine=f=440:d=$seconds,volume=enable='$mute':volume=0"],
      if (video) ...['-pix_fmt', 'yuv420p'],
      if (video && audio) '-shortest',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  test('视频：先找停顿，面板上的估算和成片一致；成品叫“名字_精炼”，存到存放位置', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('口播.mp4');
    final scan = (await controller.scan([v]))!;
    expect(scan.items.single.ok, isTrue);
    expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty, reason: '找完停顿，临时文件已清理');
    expect(scan.result(FilterMode.steady), greaterThan(scan.result(FilterMode.refined) - 0.01), reason: '稳健剪得最少');
    expect(scan.worth(FilterMode.refined), isTrue);
    final estimate = scan.result(FilterMode.refined);
    final o = await controller.run(scan, FilterMode.refined);
    expect(o.errors, isEmpty);
    expect(o.results.single.processedSeconds, closeTo(estimate, 0.15), reason: '面板上写的剪完多长');
    final r = o.results.single;
    expect(r.removedSegments, 2);
    expect(r.originalSeconds, closeTo(6, 0.05));
    // 0~1.62 | 2.95~4.62 | 5.15~6（开头结尾被裁到片长，中间各加 0.04/0.12 秒保护，RMS 窗口再多约 0.01 秒），
    // 加两个 0.01 秒段间间隔。5.33.2 起切口往外挪到附近最安静的一帧（每个切口最多 0.04 秒），只会更长一点。
    expect(r.processedSeconds, inInclusiveRange(1.63 + 1.68 + 0.85 + 0.02 - 0.05, 1.63 + 1.68 + 0.85 + 0.02 + 0.2));
    expect(p.basename(r.output), '口播_精炼.mp4');
    expect(FilterController.lastMode, FilterMode.refined);
    expect(p.dirname(r.output), export);
    final probe = await executor.probe(r.output);
    expect(probe.duration!.inMilliseconds / 1000, closeTo(r.processedSeconds, 0.15));
    expect(probe.hasAudio && probe.hasVideo, isTrue);
    expect(o.reductionPercent, greaterThan(25));
    expect(controller.busy, isFalse);
    expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty, reason: '临时文件已清理');
  });

  test('稳健模式（停顿 0.8 秒才切）：0.7 秒的停顿保留', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('网课.mp4');
    final r = (await go([v], mode: FilterMode.steady)).results.single;
    expect(r.removedSegments, 1, reason: '只切掉 1.5 秒那段');
    expect(p.basename(r.output), '网课_稳健.mp4');
    expect(FilterController.lastMode, FilterMode.steady, reason: '记住上次用的');
    // 再剪一次不覆盖上一个。
    expect(p.basename((await go([v], mode: FilterMode.steady)).results.single.output), '网课_稳健_1.mp4');
  });

  test('音频 mp3：输出仍是 mp3', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await media('配音.mp3', video: false);
    final r = (await go([a])).results.single;
    expect(p.extension(r.output), '.mp3');
    expect(r.removedSegments, 2);
    final probe = await executor.probe(r.output);
    expect(probe.duration!.inMilliseconds / 1000, closeTo(r.processedSeconds, 0.15));
  });

  test('一直有声音、没有停顿：找停顿时就认出来，说清楚，不能剪', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('满.mp4', mute: 'between(t,10,11)');
    final scan = (await controller.scan([v]))!;
    expect(scan.usable, isEmpty);
    expect(scan.items.single.problem, contains('没找到明显的停顿'));
    expect(scan.items.single.unclear, isTrue);
    await expectLater(controller.run(scan, FilterMode.refined), throwsA(isA<FilterException>()));
    expect(Directory(export).existsSync() ? Directory(export).listSync() : [], isEmpty);
  });

  test('几乎没有静音：这个模式不值得剪；单个不生成文件，批量原样放进文件夹', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('少/少.mp4', mute: 'between(t,4,4.6)', seconds: 10);
    final scan = (await controller.scan([v]))!;
    expect(scan.worth(FilterMode.steady), isFalse);
    expect(scan.result(FilterMode.steady), scan.duration);
    final single = await controller.run(scan, FilterMode.steady);
    expect(single.results, isEmpty);
    expect(single.untouched, 1);
    final w = await media('少/有停顿.mp4');
    final batch = await controller.run((await controller.scan([v, w]))!, FilterMode.steady);
    expect(batch.untouched, 1);
    final copied = batch.results.firstWhere((r) => r.input == v);
    expect(p.basename(copied.output), '少_稳健.mp4');
    expect(File(copied.output).lengthSync(), File(v).lengthSync());
  });

  test('没有音轨：找停顿时记下原因', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('无声.mp4', audio: false);
    final item = (await controller.scan([v]))!.items.single;
    expect(item.ok, isFalse);
    expect(item.label, '无声.mp4');
    expect(item.problem, contains('没有音轨'));
    expect(item.problemShort, '没有声音');
  });

  test('批量：放进 非丨过滤导出_时间，保持子目录结构，剪不了的跳过', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await media('批/a.mp4');
    final b = await media('批/子目录/b.mp3', video: false);
    final c = await media('批/c.mp4', audio: false);
    final files = await FilterController.collect([p.join(tmp.path, 'in', '批')]);
    expect(files.map(p.basename), unorderedEquals(['a.mp4', 'b.mp3', 'c.mp4']));
    final scan = (await controller.scan([a, b, c]))!;
    expect(scan.problems.map((f) => f.label), ['c.mp4']);
    final o = await controller.run(scan, FilterMode.refined);
    expect(o.folder, p.join(export, '非丨过滤导出_20261129_234510'));
    expect(o.results.map((r) => p.relative(r.output, from: o.folder)), ['a_精炼.mp4', p.join('子目录', 'b_精炼.mp3')]);
    expect(o.errors, isEmpty);
  });

  test('批量取消：删除这一批生成的文件和空了的目录', () async {
    if (skip != null) return markTestSkipped(skip!);
    final files = [for (var i = 1; i <= 3; i++) await media('取消/$i.mp4')];
    final scan = (await controller.scan(files))!;
    controller.addListener(() {
      if (controller.status == '正在剪 2/3…') controller.cancel();
    });
    final o = await controller.run(scan, FilterMode.refined);
    expect(o.cancelled, isTrue);
    expect(Directory(o.folder!).existsSync(), isFalse);
    expect(controller.busy, isFalse);
  });

  test('找停顿时可以停止', () async {
    if (skip != null) return markTestSkipped(skip!);
    final files = [for (var i = 1; i <= 3; i++) await media('停/$i.mp4')];
    controller.addListener(() {
      if (controller.scanning) controller.cancel();
    });
    expect(await controller.scan(files), isNull);
    expect(controller.busy, isFalse);
  });

  test('音轨比画面晚开始：检测和裁剪用同一条时间轴，讲话不丢；奇数宽高', () async {
    if (skip != null) return markTestSkipped(skip!);
    // 声音 6 秒（1~2 秒有声），晚 2 秒开始：讲话在原片的 3~4 秒。
    final a = await media('晚/声音.wav', video: false, mute: 'not(between(t,1,2))');
    final v = p.join(tmp.path, 'in', '晚', '音轨晚开始.mp4');
    final r0 = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=321x241:r=25:d=8', //
      '-itsoffset', '2', '-i', a, '-map', '0:v', '-map', '1:a', '-c:v', 'libx264', '-c:a', 'aac', v,
    ]);
    expect(r0.ok, isTrue, reason: r0.log);
    final r = (await go([v])).results.single;
    final probe = await executor.probe(r.output);
    expect((probe.width, probe.height), (320, 240));
    // 留下的应该是原片 3~4 秒附近这一段（加前后保护），约 1.2 秒，而且有声音。
    expect(r.processedSeconds, closeTo(1.17, 0.2));
    final pcm = p.join(tmp.path, 'check.raw');
    await executor.run(['-y', '-loglevel', 'error', '-i', r.output, '-ac', '1', '-f', 's16le', pcm]);
    final bytes = File(pcm).readAsBytesSync().buffer.asInt16List();
    // 测试用正弦波峰值约 4000（1/8 满幅），|x| > 1000 的采样约占 78%。
    final loud = bytes.where((x) => x.abs() > 1000).length;
    expect(loud / bytes.length, greaterThan(0.5), reason: '保留下来的大部分应是讲话');
  });

  test('左右声道反相的声音不会被当成静音', () async {
    if (skip != null) return markTestSkipped(skip!);
    final out = p.join(tmp.path, 'in', '反相.wav');
    await Directory(p.dirname(out)).create(recursive: true);
    final r0 = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=440:d=6', //
      '-af', "volume='if(between(t,1,2)+between(t,4,5),1,0)':eval=frame,pan=stereo|c0=c0|c1=-1*c0", out,
    ]);
    expect(r0.ok, isTrue, reason: r0.log);
    final r = (await go([out])).results.single;
    expect(r.processedSeconds, closeTo(2.3, 0.3), reason: '两段 1 秒的讲话都在');
  });

  test('低帧率录屏：短窗口里也有画面', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = p.join(tmp.path, 'in', '录屏.mp4');
    await Directory(p.dirname(v)).create(recursive: true);
    final r0 = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=320x240:r=0.5:d=6', //
      '-f', 'lavfi', '-i', "sine=600:d=6,volume='if(between(t,1.1,1.6)+between(t,4.2,4.8),1,0)':eval=frame",
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest', v,
    ]);
    expect(r0.ok, isTrue, reason: r0.log);
    final r = (await go([v])).results.single;
    final count = await executor.run(['-loglevel', 'error', '-i', r.output, '-map', '0:v', '-f', 'null', '-']);
    expect(count.ok, isTrue);
    final probe = await executor.probe(r.output);
    expect(probe.hasVideo, isTrue);
    expect(probe.videoDuration, closeTo(r.processedSeconds, 0.2));
  });

  test('整段静音：找停顿时认出来，不能剪', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await media('全静音.wav', video: false, mute: '1');
    final item = (await controller.scan([a]))!.items.single;
    expect(item.problem, contains('没有检测到说话声'));
    expect(item.problemShort, '没有声音');
  });

  test('存放位置就是素材文件夹时，再次拖入不会处理上次的成品；损坏文件不中断整批', () async {
    if (skip != null) return markTestSkipped(skip!);
    final dir = place = p.join(tmp.path, 'in', '素材');
    final a = await media('素材/a.mp4');
    File(p.join(dir, '坏.mp4')).writeAsStringSync('not a video');
    final first = await go([a]);
    expect(first.results, hasLength(1));
    final files = await FilterController.collect([dir]);
    expect(files.map(p.basename), unorderedEquals(['a.mp4', '坏.mp4']));
    final second = await go(files);
    expect(second.results, hasLength(1));
    expect(await FilterController.collect([dir]), unorderedEquals(files), reason: '批量文件夹里的成品也认得');
    final scan = (await controller.scan(files))!;
    expect(scan.problems.single.label, '坏.mp4');
    expect(scan.problems.single.problemShort, '读不了');
  });

  test('同一秒开始的两批导出到不同文件夹；取消第二批不影响第一批', () async {
    if (skip != null) return markTestSkipped(skip!);
    final files = [for (var i = 1; i <= 2; i++) await media('两批/$i.mp4')];
    final first = await go(files);
    final scan = (await controller.scan(files))!;
    controller.addListener(() {
      if (controller.status == '正在剪 2/2…') controller.cancel();
    });
    final second = await controller.run(scan, FilterMode.refined);
    expect(second.cancelled, isTrue);
    expect(second.folder, '${first.folder}_2');
    for (final r in first.results) {
      expect(File(r.output).existsSync(), isTrue);
    }
  });

  group('去口误', () {
    /// 假的听写：0~1.5 秒说“今天我们来聊剪辑”，3~4.5 秒从头又说了一遍，5.2 秒说了别的。
    Transcript heard() {
      TranscriptLine line(int no, double start, String text) => TranscriptLine(
        no: no,
        start: start,
        end: start + text.length * 0.18,
        text: text,
        words: [
          for (final (i, ch) in text.split('').indexed) TranscriptWord(start + i * 0.18, start + i * 0.18 + 0.18, ch),
        ],
      );
      return Transcript([line(1, 0.02, '今天我们来聊剪辑'), line(2, 3.02, '今天我们来聊剪辑'), line(3, 5.22, '好了')], duration: 6);
    }

    late int listened;
    FilterController hearing(Future<Transcript> Function(bool Function() cancelled) answer) {
      listened = 0;
      return controller = FilterController(
        EngineService.withExecutor(executor),
        workDir: Directory(p.join(tmp.path, 'work')),
        outputBase: () => place,
        transcriber: (pcm, {required duration, onProgress, isCancelled}) {
          listened++;
          expect(File(pcm).lengthSync() / 2 / 16000, closeTo(duration, 0.1), reason: '听的是 16k 单声道');
          onProgress?.call(0.5);
          return answer(isCancelled!);
        },
      );
    }

    test('听过之后连说错的前一遍一起剪；单独留下一处、整个关掉都能改回来', () async {
      if (skip != null) return markTestSkipped(skip!);
      final c = hearing((_) async => heard());
      final v = await media('口误.mp4');
      final scan = (await c.scan([v]))!;
      final plain = scan.result(FilterMode.refined);
      expect(scan.listened, isFalse);

      scan.dropRetakes = true;
      expect(await c.listen(scan), isTrue);
      expect(c.busy, isFalse);
      expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty, reason: '听完，临时文件已清理');
      expect((scan.listened, scan.retakeCount, scan.droppedCount), (true, 1, 1));
      final cut = scan.result(FilterMode.refined);
      expect(plain - cut, closeTo(1.6, 0.3), reason: '第一遍那 1.5 秒也没了');
      expect(scan.worth(FilterMode.steady), isTrue);

      final item = scan.items.single, retake = item.retakes!.single;
      scan.spare(item, retake, true);
      expect((scan.droppedCount, scan.result(FilterMode.refined)), (0, plain));
      scan.spare(item, retake, false);
      scan.dropRetakes = false;
      expect(scan.result(FilterMode.refined), plain);
      scan.dropRetakes = true;
      expect(await c.listen(scan), isTrue);
      expect(listened, 1, reason: '听过的不重听');

      final r = (await c.run(scan, FilterMode.refined)).results.single;
      expect(r.processedSeconds, closeTo(cut, 0.15));
      final probe = await executor.probe(r.output);
      expect(probe.duration!.inMilliseconds / 1000, closeTo(r.processedSeconds, 0.15));
    });

    test('听的时候可以停；听不成时说清楚原因', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await media('停听.mp4');
      var c = hearing((cancelled) async {
        while (!cancelled()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        throw AsrCancelled();
      });
      var scan = (await c.scan([v]))!..dropRetakes = true;
      final listening = c.listen(scan);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(c.listening && c.busy, isTrue);
      c.cancel();
      expect(await listening, isFalse);
      expect((c.busy, scan.listened), (false, false));
      c.dispose();

      c = hearing((_) async => throw AsrModelsMissing());
      scan = (await c.scan([v]))!..dropRetakes = true;
      await expectLater(c.listen(scan), throwsA(isA<FilterException>()));
      expect(c.busy, isFalse);
    });
  });
}

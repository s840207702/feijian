import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/filter/filter_controller.dart';
import 'package:feijian/src/features/record/record_controller.dart' show PatchTarget;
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

  test('一直有声音、分不出停顿：照样能打开面板补录，三个模式都不能剪', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await media('满.mp4', mute: 'between(t,10,11)');
    final scan = (await controller.scan([v]))!;
    final item = scan.usable.single;
    expect(item.unclear, isTrue);
    expect(scan.onlyPatch, isTrue);
    for (final m in FilterMode.values) {
      expect(scan.worth(m), isFalse, reason: m.name);
    }
    await expectLater(controller.run(scan, FilterMode.refined), throwsA(isA<FilterException>()));
    expect(Directory(export).existsSync() ? Directory(export).listSync() : [], isEmpty);
    // 补了一句：只换补录，停顿不动。
    final wav = p.join(tmp.path, '补.wav');
    await _tone(executor, wav, 1.5);
    item.addPatch(LinePatch(item.insertTarget(5), wav, 1.5));
    expect(scan.worth(FilterMode.refined), isFalse, reason: '补过也不剪停顿');
    final r = (await controller.run(scan, null)).results.single;
    expect(r.processedSeconds, closeTo(item.duration + 1.5, 0.2));
    expect(p.basename(r.output), contains(filterPatchedName));
    // AI 调用补录也照样能补。
    expect((await controller.scan([v], patchOnly: true))!.usable.single.ok, isTrue);
  });

  test('批量里夹一个分不出停顿的：选了模式，补过的只换补录，没补的跳过', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await media('批/满.mp4', mute: 'between(t,10,11)');
    final b = await media('批/有停顿.mp4');
    final scan = (await controller.scan([a, b]))!;
    expect(scan.usable, hasLength(2));
    expect(scan.onlyPatch, isFalse);
    expect(scan.skipped(FilterMode.compact), 1);
    expect(scan.skipped(null), 0);
    final clear = scan.usable.firstWhere((f) => !f.noPauses);
    expect(scan.result(FilterMode.compact), closeTo(clear.plan(FilterMode.compact).result, 0.01), reason: '跳过的不算进去');
    expect(scan.before(FilterMode.compact), clear.duration);
    final out = await controller.run(scan, FilterMode.compact);
    expect(out.results.map((r) => r.input), [b]);
    final full = scan.usable.firstWhere((f) => f.noPauses);
    final wav = p.join(tmp.path, '补2.wav');
    await _tone(executor, wav, 1);
    full.addPatch(LinePatch(full.insertTarget(3), wav, 1));
    expect(scan.skipped(FilterMode.compact), 0);
    final again = await controller.run(scan, FilterMode.compact);
    final names = again.results.map((r) => p.basename(r.output)).toList();
    expect(names, hasLength(2));
    expect(names.where((n) => n.contains(filterPatchedName)), hasLength(1));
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

  group('补录接进成片', () {
    /// 一段里 [hz] 那个音有多响（峰值 dB），别的音滤掉。
    Future<double> tone(String file, int hz, double from, double to) async {
      final r = await executor.run([
        '-hide_banner', '-i', file, '-af', //
        'atrim=$from:$to,bandpass=f=$hz:w=60,bandpass=f=$hz:w=60,volumedetect', '-vn', '-f', 'null', '-',
      ]);
      return double.parse(RegExp(r'max_volume: (-?[\d.]+) dB').firstMatch(r.log)!.group(1)!);
    }

    /// 补录的声音：880 赫兹，和原片（440 赫兹）分得清，按原片的真实音量录。
    Future<String> wav(String name, double seconds, double peakDb) async {
      final out = p.join(tmp.path, 'in', name);
      final r = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'aevalsrc=sin(2*PI*880*t):d=$seconds:s=48000', //
        '-af', 'volume=${peakDb}dB', '-ac', '1', '-c:a', 'pcm_s24le', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      return out;
    }

    /// 每一帧画面的指纹。
    Future<List<String>> frames(String file, double from, double to) async {
      final out = p.join(tmp.path, 'frames_${DateTime.now().microsecondsSinceEpoch}.txt');
      final r = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-i',
        file,
        '-vf',
        'trim=$from:$to,scale=32:24,format=gray,lutyuv=y=floor(val/24)*24',
        '-an',
        '-f',
        'framemd5',
        out, //
      ]);
      expect(r.ok, isTrue, reason: r.log);
      return [
        for (final l in File(out).readAsLinesSync())
          if (!l.startsWith('#')) l.split(',').last.trim(),
      ];
    }

    for (final channels in [1, 2]) {
      test('只换补录（原片 $channels 声道）：停顿不动，新声音在原位、一样响，画面跟着拉长', () async {
        if (skip != null) return markTestSkipped(skip!);
        final mono = await media('口播.mp4');
        var v = mono;
        if (channels == 2) {
          v = p.join(tmp.path, 'in', '双声道.mp4');
          await executor.run([
            '-y',
            '-loglevel',
            'error',
            '-i',
            mono,
            '-c:v',
            'copy',
            '-af',
            'pan=stereo|c0=c0|c1=c0',
            v,
          ]);
        }
        final before = File(v).readAsBytesSync();
        final scan = (await controller.scan([v]))!;
        final f = scan.usable.single;
        expect(f.channels, channels);
        // 重录 3～4.5 秒那句，新录的 2.5 秒。
        final target = f.replaceTarget(3, 4.5, before: 1.5, after: 5.2);
        expect(target.start, inInclusiveRange(2.7, 3.05));
        expect(target.end, inInclusiveRange(4.45, 4.8));
        final source = await tone(v, 440, 0.3, 1.2);
        f.addPatch(LinePatch(target, await wav('补.wav', 2.5, source), 2.5));
        // 参照音量就是原片真实的说话音量（正弦波峰值比有效值高 3 dB）。
        expect(target.reference!.speechDb + 3, closeTo(source, 1));

        expect(scan.result(null), closeTo(6 - (target.end - target.start) + 2.5, 0.01));
        final o = await controller.run(scan, null);
        expect(o.errors, isEmpty);
        final out = o.results.single.output;
        expect(p.basename(out), '${p.basenameWithoutExtension(v)}_已补录.mp4');
        expect(o.results.single.processedSeconds, closeTo(scan.result(null), 0.12));
        expect(File(v).readAsBytesSync(), before, reason: '原片不动');

        final at = target.start;
        expect(await tone(out, 880, at + 0.3, at + 2.2), closeTo(await tone(out, 440, 0.3, 1.2), 0.8), reason: '一样响');
        expect(await tone(out, 440, at + 0.1, at + 2.4), lessThan(-50), reason: '原来那句不在了');
        expect(await tone(out, 440, at + 2.5 + 0.8, at + 2.5 + 1.3), greaterThan(-25), reason: '后面的话还在，没错位');
        expect(await tone(out, 880, 0, at - 0.1), lessThan(-50));
        expect(await tone(out, 440, 0.3, 1.2), closeTo(source, 0.5), reason: '没动过的地方和原片一样响');
        final probe = await executor.probe(out);
        expect(probe.videoDuration, closeTo(o.results.single.processedSeconds, 0.1), reason: '画面和声音一样长');
        expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty);
      });
    }

    test('中间插一句：画面停在前一帧，后面接着放', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await media('插.mp4');
      final scan = (await controller.scan([v]))!;
      final f = scan.usable.single;
      final target = f.insertTarget(2.2);
      f.addPatch(LinePatch(target, await wav('插.wav', 2, -20), 2));
      final o = await controller.run(scan, null);
      expect(o.results.single.processedSeconds, closeTo(8, 0.12));
      final out = o.results.single.output;
      final held = await frames(out, target.start + 0.1, target.start + 1.9);
      expect(held.length, closeTo(45, 2));
      expect(held.toSet().length, lessThanOrEqualTo(2), reason: '插入的时候画面不动');
      final after = await frames(out, target.start + 2.1, target.start + 3.9);
      expect(after.toSet().length, greaterThan(5), reason: '插完接着动');
      expect(await tone(out, 880, target.start + 0.3, target.start + 1.7), closeTo(-20, 1));
      expect(await tone(out, 440, 5.2, 6.3), greaterThan(-25), reason: '原来 3 秒开始的话在 5 秒开始');
    });

    test('声音比画面晚 1 秒开始：只换补录时，补录前面那段音画照样对得上', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = p.join(tmp.path, 'in', '晚.mp4');
      Directory(p.dirname(v)).createSync(recursive: true);
      final r = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=320x240:r=25:d=7', //
        '-itsoffset', '1', '-f', 'lavfi', '-i', "sine=f=440:d=6,volume=enable='$silences':volume=0",
        '-pix_fmt', 'yuv420p', '-c:a', 'aac', v,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final scan = (await controller.scan([v]))!;
      final f = scan.usable.single;
      f.addPatch(LinePatch(f.insertTarget(5), await wav('晚.wav', 1, -20), 1));
      final out = (await controller.run(scan, null)).results.single.output;
      expect(await tone(out, 440, 0.1, 0.85), lessThan(-50), reason: '原片头 1 秒没有声音');
      expect(await tone(out, 440, 1.15, 2.35), greaterThan(-25), reason: '声音从 1 秒开始');
    });

    test('贴着片头插一句：停住的是第一帧，接着放时不倒跳', () async {
      if (skip != null) return markTestSkipped(skip!);
      // 第一帧全黑、后面全白：停错一帧一眼看得出。
      final v = p.join(tmp.path, 'in', '头.mp4');
      Directory(p.dirname(v)).createSync(recursive: true);
      final r = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=white:s=320x240:r=25:d=6', //
        '-f', 'lavfi', '-i', "sine=f=440:d=6,volume=enable='$silences':volume=0",
        '-vf', "geq=lum='if(eq(N,0),0,255)':cb=128:cr=128", '-pix_fmt', 'yuv420p', '-shortest', v,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final scan = (await controller.scan([v]))!;
      final f = scan.usable.single;
      final head = PatchTarget(source: v, start: 0, end: 0, duration: f.duration);
      f.addPatch(LinePatch(head, await wav('头.wav', 1, -20), 1));
      final out = (await controller.run(scan, null)).results.single.output;
      // 插完接着放的第一帧就是原片第一帧：停住的和它一样。
      final next = (await frames(out, 1, 1.04)).single;
      expect((await frames(out, 0.1, 0.9)).toSet(), {next});
      expect((await frames(out, 1.2, 1.24)).single, isNot(next), reason: '第一帧是黑的，后面是白的');
    });

    test('画面比声音长：插在后面只有画面的地方，插两句不会互相顶掉', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = p.join(tmp.path, 'in', '片尾.mp4');
      Directory(p.dirname(v)).createSync(recursive: true);
      final r = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=320x240:r=25:d=10', //
        '-f', 'lavfi', '-i', "sine=f=440:d=6,volume=enable='$silences':volume=0", '-pix_fmt', 'yuv420p', v,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final f = (await controller.scan([v]))!.usable.single;
      final (a, b) = (f.insertTarget(8), f.insertTarget(9));
      expect(a.start, closeTo(8, 0.01));
      expect(b.start, closeTo(9, 0.01));
      f
        ..addPatch(LinePatch(a, await wav('尾1.wav', 1, -20), 1))
        ..addPatch(LinePatch(b, await wav('尾2.wav', 1, -20), 1));
      expect(f.patches, hasLength(2));
    });

    test('选模式：停顿照剪，补录一起换进去；撤掉就还是原来的', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await media('一起.mp4');
      final scan = (await controller.scan([v]))!;
      final f = scan.usable.single;
      final plain = scan.result(FilterMode.refined);
      final patch = LinePatch(f.replaceTarget(3, 4.5, before: 1.5, after: 5.2), await wav('一起.wav', 1, -20), 1);
      f.addPatch(patch);
      expect(scan.result(FilterMode.refined), closeTo(plain - 0.67, 0.2));
      final o = await controller.run(scan, FilterMode.refined);
      expect(o.errors, isEmpty);
      expect(p.basename(o.results.single.output), '一起_精炼.mp4');
      expect(o.results.single.processedSeconds, closeTo(scan.result(FilterMode.refined), 0.15));
      // 再拖进来，补过的还在，不用重录；换个页面（AI 调用每次也是新的）就从头来。
      final again = (await controller.scan([v]))!;
      expect(again.patchCount, 1);
      expect(again.result(FilterMode.refined), closeTo(scan.result(FilterMode.refined), 1e-9));
      again.usable.single.removePatch(patch);
      expect(again.result(FilterMode.refined), plain);
      expect((await controller.scan([v]))!.patchCount, 0);
    });

    test('只有声音的：格式、声道照原来的；几处一起换', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await media('旁白.wav', video: false);
      final scan = (await controller.scan([v]))!;
      final f = scan.usable.single;
      f
        ..addPatch(LinePatch(f.replaceTarget(3, 4.5, before: 1.5, after: 5.2), await wav('a.wav', 1, -20), 1))
        ..addPatch(LinePatch(f.insertTarget(0), await wav('b.wav', 1.2, -20), 1.2));
      final o = await controller.run(scan, null);
      expect(o.errors, isEmpty);
      expect(p.basename(o.results.single.output), '旁白_已补录.wav');
      expect(o.results.single.processedSeconds, closeTo(scan.result(null), 0.02));
      final probe = await executor.probe(o.results.single.output);
      expect((probe.audioChannels, probe.audioSampleRate), (f.channels, f.probe!.audioSampleRate));
    });

    test('一批里只有一个补过：只换补录时只出那一个', () async {
      if (skip != null) return markTestSkipped(skip!);
      final scan = (await controller.scan([await media('批补/1.mp4'), await media('批补/2.mp4')]))!;
      final f = scan.usable.last;
      f.addPatch(LinePatch(f.insertTarget(2.2), await wav('批.wav', 1, -20), 1));
      final o = await controller.run(scan, null);
      expect(o.folder, isNull);
      expect(p.basename(o.results.single.output), '2_已补录.mp4');
    });

    test('补录的 WAV 被挪走了：说清楚是哪个，不出半成品', () async {
      if (skip != null) return markTestSkipped(skip!);
      final scan = (await controller.scan([await media('丢.mp4')]))!;
      final f = scan.usable.single;
      f.addPatch(LinePatch(f.insertTarget(2.2), p.join(tmp.path, '没有.wav'), 1));
      await expectLater(
        controller.run(scan, null),
        throwsA(isA<FilterException>().having((e) => e.message, '说明', contains('没有.wav'))),
      );
      expect(controller.busy, isFalse);
    });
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

    test('还在听的时候就出片（只换补录、选句面板刚关）：先停下听的，不报“正在处理中”', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await media('边听边出.mp4');
      final c = hearing((cancelled) async {
        while (!cancelled()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        // 识别要算完手上这一块才停。
        await Future<void>.delayed(const Duration(milliseconds: 400));
        throw AsrCancelled();
      });
      final scan = (await c.scan([v]))!;
      final wav = p.join(tmp.path, 'in', '补.wav');
      final made = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=f=880:d=1', '-ac', '1', wav, //
      ]);
      expect(made.ok, isTrue, reason: made.log);
      scan.usable.single.addPatch(LinePatch(scan.usable.single.insertTarget(2.2), wav, 1));
      final listening = c.listen(scan);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(c.listening, isTrue);
      final o = await c.run(scan, null);
      expect(o.results.single.processedSeconds, closeTo(7, 0.15));
      expect(await listening, isFalse);
      // 关掉选句面板时停了，紧接着又打开去口误：等上一次停稳再听，不报错。
      final again = hearing((cancelled) async {
        if (listened > 1) return heard();
        while (!cancelled()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
        throw AsrCancelled();
      });
      final scan2 = (await again.scan([v]))!;
      unawaited(again.listen(scan2));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      again.cancel();
      expect(await again.listen(scan2), isTrue);
      expect(scan2.listened, isTrue);
    });
  });
}

/// 补录用的一段声音：[seconds] 秒 440Hz。
Future<void> _tone(ProcessMediaExecutor executor, String out, double seconds) async {
  final r = await executor.run([
    '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'aevalsrc=0.3*sin(2*PI*440*t):d=$seconds:s=48000', //
    '-ac', '1', '-c:a', 'pcm_s16le', out,
  ]);
  expect(r.ok, isTrue, reason: r.log);
}

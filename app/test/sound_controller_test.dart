import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:feijian/src/features/miyin/sound_controller.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/sound/denoiser.dart';
import 'package:feijian/src/services/sound/separator.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 假的降噪：把声音调小到四分之一（约 -12dB），用来确认成品里放的是处理过的声音。
class _QuarterDenoiser implements PcmDenoiser {
  int calls = 0;
  final channels = <int>[];

  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls++;
    this.channels.add(channels);
    final bytes = await File(input).readAsBytes();
    final data = Float32List.view(Uint8List.fromList(bytes).buffer, 0, bytes.length ~/ 4);
    for (var i = 0; i < data.length; i++) {
      data[i] *= 0.25;
    }
    onProgress?.call(0.5);
    await File(output).writeAsBytes(data.buffer.asUint8List());
    onProgress?.call(1);
  }
}

/// 一直不结束，等到取消才抛出。
class _StuckDenoiser implements PcmDenoiser {
  final started = Completer<void>();

  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    started.complete();
    while (!(isCancelled?.call() ?? false)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw const SoundCancelled();
  }
}

class _BrokenDenoiser implements PcmDenoiser {
  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async => throw const SoundException('模型坏了');
}

/// 假的人声分离：人声是原声的一半响，伴奏是四分之一响。[failAfterVocals] 时写完人声就出错。
class _FakeSeparator implements PcmSeparator {
  _FakeSeparator({this.failAfterVocals = false});
  final bool failAfterVocals;

  @override
  Future<void> separate({
    required String input,
    required String vocals,
    required String music,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final bytes = await File(input).readAsBytes();
    Float32List scaled(double k) {
      final data = Float32List.fromList(Float32List.view(Uint8List.fromList(bytes).buffer, 0, bytes.length ~/ 4));
      for (var i = 0; i < data.length; i++) {
        data[i] *= k;
      }
      return data;
    }

    await File(vocals).writeAsBytes(scaled(0.5).buffer.asUint8List());
    if (failAfterVocals) throw const SoundException('分到一半坏了');
    await File(music).writeAsBytes(scaled(0.25).buffer.asUint8List());
    onProgress?.call(1);
  }
}

/// 用真实 ffmpeg 跑觅音的音量统一、降噪、人声分离流程（模型换成假的）：筛选、命名、输出位置、停止、出错。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late Directory work;
  late EngineService engine;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('sound_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    work = Directory(p.join(tmp.path, 'work'));
    engine = EngineService.withExecutor(executor, concurrency: 3);
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  SoundController make({PcmDenoiser? denoiser, PcmSeparator? separator}) => SoundController(
    engine,
    outputBase: () => desktop,
    now: () => DateTime(2026, 12, 12, 9, 30, 5),
    workDir: work,
    denoiser: () => denoiser ?? _QuarterDenoiser(),
    separator: () => separator ?? _FakeSeparator(),
  );

  Future<void> ffmpeg(List<String> args) async {
    final r = await executor.run(['-y', '-loglevel', 'error', ...args]);
    expect(r.ok, isTrue, reason: r.log);
  }

  /// 一段像说话的声音；[video] 时带画面，[channels] 是声道数。
  Future<String> clip(String name, {double volume = 0.1, bool video = false, int channels = 2, int seconds = 4}) async {
    final out = p.join(tmp.path, 'in', name);
    await Directory(p.dirname(out)).create(recursive: true);
    await ffmpeg([
      if (video) ...['-f', 'lavfi', '-i', 'testsrc2=s=320x240:r=25:d=$seconds'],
      '-f', 'lavfi', '-i', 'anoisesrc=d=$seconds:c=pink:r=44100:a=0.5', //
      '-af', 'tremolo=f=3:d=0.7,volume=$volume',
      '-ac', '$channels',
      if (video) ...['-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-shortest'],
      out,
    ]);
    return out;
  }

  Future<LoudnessStats> measure(String path) async {
    final r = await executor.run(loudnessMeasureArgs(path));
    expect(r.ok, isTrue, reason: r.log);
    return parseLoudness(r.log)!;
  }

  Future<SoundResult> run(SoundController c, List<String> paths, SoundAction action) async {
    final drop = await c.inspect(paths);
    SoundResult? result;
    final error = await c.run(drop.items, action, onDone: (r) => result = r);
    expect(error, isNull);
    return result!;
  }

  test('拖入：只留有声音的视频和音频，其余说明原因', () async {
    final c = make();
    addTearDown(c.dispose);
    final dir = p.join(tmp.path, 'in');
    await clip('口播.mp4', video: true);
    await clip('子目录/录音.mp3');
    await ffmpeg(['-f', 'lavfi', '-i', 'testsrc2=s=320x240:r=25:d=1', '-an', p.join(dir, '没声音.mp4')]);
    await File(p.join(dir, '说明.txt')).writeAsString('x');
    await File(p.join(dir, '坏的.wav')).writeAsString('不是音频');
    final drop = await c.inspect([dir]);
    expect(drop.items.map((f) => p.basename(f.path)), unorderedEquals(['口播.mp4', '录音.mp3']));
    expect(drop.items.firstWhere((f) => f.path.endsWith('.mp4')).isVideo, isTrue);
    expect(drop.items.first.probe.audioChannels, 2);
    expect(drop.notes.join('\n'), allOf(contains('没有声音，已跳过：没声音.mp4'), contains('无法读取'), contains('其余已忽略')));
    expect(c.inspecting, isFalse);

    final none = await c.inspect([p.join(dir, '说明.txt')]);
    expect(none.items, isEmpty);
    expect(none.notes, ['没有找到视频或音频']);
  }, skip: skip);

  test('音量统一：一个文件直接放桌面，调到标准响度', () async {
    final c = make();
    addTearDown(c.dispose);
    final input = await clip('轻.wav', volume: 0.02);
    expect((await measure(input)).integrated, lessThan(-35));
    final r = await run(c, [input], SoundAction.loudness);
    expect(r.outputs, [p.join(desktop, '轻_音量统一.wav')]);
    expect((r.folder, r.cancelled), (null, false));
    expect(r.errors, isEmpty);
    expect((await measure(r.outputs.single)).integrated, closeTo(loudnessTarget, 1));
    expect(AppProgress.current.value?.percent, 100);
    expect(c.busy, isFalse);
  }, skip: skip);

  test('音量统一：多个文件放进一个文件夹；视频还是视频，没声音的跳过，本来就标准的原样放进去', () async {
    final c = make();
    addTearDown(c.dispose);
    await clip('采访.mp4', volume: 0.03, video: true);
    await clip('片头.mp3', volume: 8);
    final mute = p.join(tmp.path, 'in', '空.wav');
    await ffmpeg(['-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=stereo', '-t', '2', mute]);
    // 做一个正好是标准响度的。
    final rough = await clip('粗.wav', volume: 0.3);
    final gain = loudnessTarget - (await measure(rough)).integrated;
    final standard = p.join(tmp.path, 'in', '标准.wav');
    await ffmpeg(['-i', rough, '-af', 'volume=${gain.toStringAsFixed(2)}dB', standard]);
    await File(rough).delete();

    final r = await run(c, [p.join(tmp.path, 'in')], SoundAction.loudness);
    final folder = p.join(desktop, '非丨觅音导出_20261212_093005');
    expect(r.folder, folder);
    expect(r.outputs.map(p.basename), unorderedEquals(['采访_音量统一.mp4', '片头_音量统一.mp3', '标准_音量统一.wav']));
    expect((r.silent, r.untouched), (1, 1));
    expect(r.errors, isEmpty);
    final out = await executor.probe(p.join(folder, '采访_音量统一.mp4'));
    expect((out.hasVideo, out.width, out.videoCodec), (true, 320, 'h264'));
    for (final name in ['采访_音量统一.mp4', '片头_音量统一.mp3']) {
      expect((await measure(p.join(folder, name))).integrated, closeTo(loudnessTarget, 1), reason: name);
    }
    expect(File(p.join(folder, '标准_音量统一.wav')).lengthSync(), File(standard).lengthSync());

    // 只拖这一个标准的：不出成品。
    final alone = await run(c, [standard], SoundAction.loudness);
    expect(alone.outputs, isEmpty);
    expect((alone.untouched, alone.folder), (1, null));
    expect(Directory(desktop).listSync().whereType<File>(), isEmpty);
  }, skip: skip);

  test('降噪：视频的画面原样搬，声音换成处理过的；中间文件删干净', () async {
    final fake = _QuarterDenoiser();
    final c = make(denoiser: fake);
    addTearDown(c.dispose);
    final input = await clip('录屏.mov', volume: 0.5, video: true);
    final before = await measure(input);
    final r = await run(c, [input], SoundAction.denoise);
    expect(r.outputs, [p.join(desktop, '录屏_降噪.mov')]);
    expect(r.errors, isEmpty);
    final a = await executor.probe(input), b = await executor.probe(r.outputs.single);
    expect((b.width, b.videoCodec, b.hasAudio, b.audioChannels), (a.width, a.videoCodec, true, 2));
    expect(b.duration!.inMilliseconds, closeTo(a.duration!.inMilliseconds, 100));
    expect((await measure(r.outputs.single)).integrated, closeTo(before.integrated - 12, 1.5));
    expect(fake.calls, 1);
    expect(fake.channels, [2]);
    expect(work.listSync(), isEmpty);
  }, skip: skip);

  test('降噪：单声道还是单声道，一批放进文件夹，重名加序号', () async {
    final fake = _QuarterDenoiser();
    final c = make(denoiser: fake);
    addTearDown(c.dispose);
    final mono = await clip('a/旁白.wav', channels: 1);
    final same = await clip('b/旁白.wav');
    final r = await run(c, [mono, same], SoundAction.denoise);
    expect(r.outputs.map(p.basename), ['旁白_降噪.wav', '旁白_降噪_1.wav']);
    expect(r.folder, p.join(desktop, '非丨觅音导出_20261212_093005'));
    expect((await executor.probe(r.outputs[0])).audioChannels, 1);
    expect((await executor.probe(r.outputs[1])).audioChannels, 2);
    expect(fake.channels, [1, 2]);
  }, skip: skip);

  test('降噪中途停止：不留成品、不留中间文件；这期间不能再开一批', () async {
    final stuck = _StuckDenoiser();
    final c = make(denoiser: stuck);
    addTearDown(c.dispose);
    final drop = await c.inspect([await clip('长.wav'), await clip('长2.wav')]);
    SoundResult? result;
    final running = c.run(drop.items, SoundAction.denoise, onDone: (r) => result = r);
    await stuck.started.future;
    expect(c.busy, isTrue);
    expect(c.busyText, '正在降噪…');
    expect(await c.run(drop.items, SoundAction.loudness, onDone: (_) {}), '上一批还在处理，请稍等');
    c.cancel();
    expect(await running, isNull);
    expect((result!.cancelled, result!.folder), (true, null));
    expect(result!.outputs, isEmpty);
    expect(result!.errors, isEmpty);
    expect(Directory(desktop).listSync(), isEmpty, reason: '空的输出文件夹要删掉');
    expect(work.listSync(), isEmpty);
    expect(c.busy, isFalse);
  }, skip: skip);

  test('降噪出错：说明是哪个文件、什么原因', () async {
    final c = make(denoiser: _BrokenDenoiser());
    addTearDown(c.dispose);
    final r = await run(c, [await clip('坏.wav')], SoundAction.denoise);
    expect(r.outputs, isEmpty);
    expect(r.errors, [('坏.wav', '模型坏了')]);
    expect(Directory(desktop).listSync(), isEmpty);
    expect(work.listSync(), isEmpty);
  }, skip: skip);

  test('人声分离：一个视频出两个 WAV（人声、伴奏），直接放桌面；中间文件删干净', () async {
    final c = make();
    addTearDown(c.dispose);
    final input = await clip('MV.mp4', volume: 0.5, video: true, channels: 1);
    final before = await measure(input);
    final r = await run(c, [input], SoundAction.separate);
    expect(r.outputs, [p.join(desktop, 'MV_人声.wav'), p.join(desktop, 'MV_伴奏.wav')]);
    expect(r.folder, isNull);
    expect(r.errors, isEmpty);
    for (final (out, drop) in [(r.outputs[0], 6.0), (r.outputs[1], 12.0)]) {
      final probe = await executor.probe(out);
      expect(
        (probe.hasVideo, probe.audioChannels, probe.audioSampleRate, probe.audioCodec),
        (false, 2, 44100, 'pcm_s16le'),
      );
      expect(probe.duration!.inMilliseconds, closeTo(4000, 100));
      expect((await measure(out)).integrated, closeTo(before.integrated - drop, 1.5), reason: p.basename(out));
    }
    expect(work.listSync(), isEmpty);
    expect(AppProgress.current.value?.percent, 100);
  }, skip: skip);

  test('人声分离：一批放进文件夹，重名的成对加序号', () async {
    final c = make();
    addTearDown(c.dispose);
    final r = await run(c, [await clip('a/歌.mp3'), await clip('b/歌.wav')], SoundAction.separate);
    final folder = p.join(desktop, '非丨觅音导出_20261212_093005');
    expect(r.folder, folder);
    expect(r.outputs.map(p.basename), ['歌_人声.wav', '歌_伴奏.wav', '歌_1_人声.wav', '歌_1_伴奏.wav']);
    expect(Directory(folder).listSync().length, 4);
  }, skip: skip);

  test('人声分离分到一半出错：两个成品都不留', () async {
    final c = make(separator: _FakeSeparator(failAfterVocals: true));
    addTearDown(c.dispose);
    final r = await run(c, [await clip('坏.wav')], SoundAction.separate);
    expect(r.outputs, isEmpty);
    expect(r.errors, [('坏.wav', '分到一半坏了')]);
    expect(Directory(desktop).listSync(), isEmpty);
    expect(work.listSync(), isEmpty);
  }, skip: skip);
}

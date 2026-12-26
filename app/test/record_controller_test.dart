import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feijian/src/agent/agent_args.dart';
import 'package:feijian/src/agent/agent_job.dart';
import 'package:feijian/src/agent/agent_tools.dart';
import 'package:feijian/src/features/record/record_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/disk_space.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/mic.dart';
import 'package:feijian/src/services/sound/denoiser.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'fake_mic.dart';

class _CountingDenoiser implements PcmDenoiser {
  int calls = 0;

  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls++;
    await File(input).copy(output);
  }
}

/// 换麦克风要等一会儿的假麦克风。
class _SlowMic extends FakeMic {
  _SlowMic({super.list});
  Completer<void>? slow;

  @override
  Future<Stream<Uint8List>> open(MicDevice? device) async {
    await slow?.future;
    return super.open(device);
  }
}

/// 降噪要等放行才做完。
class _SlowDenoiser implements PcmDenoiser {
  final gate = Completer<void>();

  @override
  Future<void> denoise({
    required String input,
    required String output,
    required int channels,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    await gate.future;
    await File(input).copy(output);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late MediaExecutor executor;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('feijian_record_');
    AppSettings.instance = AppSettings(File(p.join(dir.path, 'settings.json')));
    executor = (await EngineService.create()).executor!;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

  Future<RecordController> open(FakeMic mic, {PatchTarget? target, PcmDenoiser? denoiser}) async {
    final c = RecordController(
      executor: executor,
      mic: mic,
      target: target,
      countdownFrom: 0,
      workRoot: Directory(p.join(dir.path, 'work')),
      denoiser: denoiser == null ? null : () => denoiser,
    );
    addTearDown(() async {
      c.dispose();
      await settle();
    });
    await c.start();
    return c;
  }

  Future<Take?> record(RecordController c, FakeMic mic, Int16List sound) async {
    await c.toggle();
    expect(c.phase, RecordPhase.recording);
    mic.push(sound);
    await settle();
    return c.stopRecording();
  }

  /// 成品这段说话有多响（峰值 dB）。
  Future<double> peakOf(String file, {double from = 0, double? to}) async {
    final r = await executor.run([
      '-hide_banner', if (from > 0) ...['-ss', '$from'], if (to != null) ...['-to', '$to'], //
      '-i', file, '-af', 'volumedetect', '-f', 'null', '-',
    ]);
    return double.parse(RegExp(r'max_volume: (-?[\d.]+) dB').firstMatch(r.log)!.group(1)!);
  }

  Future<String> source({double volume = 0.5, String name = '口播.mp4'}) async {
    final out = p.join(dir.path, name);
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=gray:s=320x180:r=25:d=12', //
      '-f', 'lavfi', '-i', "aevalsrc='$volume*sin(2*PI*220*t)*lt(mod(t,4),3)+0.0006*(random(0)-0.5)':d=12:s=48000",
      '-pix_fmt', 'yuv420p', '-shortest', out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  test('录一条：首尾空白裁掉，录的时候写盘，关掉面板临时文件清干净', () async {
    final mic = FakeMic();
    final c = await open(mic);
    expect(c.trouble, isNull);
    final take = await record(c, mic, tone([(1, 0), (2, 0.3), (1.5, 0)]));
    expect(take!.total, closeTo(4.5, 0.05));
    expect(take.trim.start, closeTo(0.88, 0.08));
    expect(take.trim.end, closeTo(3.22, 0.08));
    expect(take.flaw, isNull);
    expect(File(take.pcm).lengthSync(), closeTo(4.5 * 96000, 9600));

    final out = Directory(p.join(dir.path, 'out'))..createSync();
    final made = await c.save(fallback: out.path, now: DateTime(2026, 12, 17, 15, 30));
    expect(p.basename(made.path), '录音_1217_1530.wav');
    final info = await executor.probe(made.path);
    expect(info.duration!.inMilliseconds / 1000, closeTo(take.seconds, 0.05));
  });

  test('临时文件夹建不起来：说清楚，不卡在“正在打开”', () async {
    final blocker = File(p.join(dir.path, 'blocker'))..writeAsStringSync('');
    final c = RecordController(
      executor: executor,
      mic: FakeMic(),
      countdownFrom: 0,
      workRoot: Directory(p.join(blocker.path, 'work')),
    );
    addTearDown(c.dispose);
    await c.start();
    expect(c.opening, isFalse);
    expect(c.notice, contains('建不起来'));
    c.notice = null;
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    expect(c.notice, contains('建不起来'));
  });

  test('正在换麦克风时按录：换好以前不开录', () async {
    final mic = _SlowMic(list: [FakeMic.builtIn, FakeMic.usb]);
    final c = await open(mic);
    mic.slow = Completer<void>();
    final switching = c.connect(FakeMic.usb);
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    mic.slow!.complete();
    await switching;
    expect((c.trouble, c.device), (null, FakeMic.usb));
    await c.toggle();
    expect(c.phase, RecordPhase.recording);
  });

  test('正在存的时候不能再开录（存完面板一关，新录的会被一起清掉）', () async {
    final mic = FakeMic();
    final c = await open(mic);
    await record(c, mic, tone([(0.3, 0), (1, 0.3), (0.3, 0)]));
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    final saving = c.save(fallback: out.path, now: DateTime(2026));
    expect(c.saving, isTrue);
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    await saving;
    expect(c.saving, isFalse);
  });

  test('试听还在处理时开录了：处理完也不放出来', () async {
    final mic = FakeMic();
    final slow = _SlowDenoiser();
    final c = await open(mic, denoiser: slow);
    final take = (await record(c, mic, tone([(0.3, 0), (1, 0.3), (0.3, 0)])))!;
    c.setDenoise(true);
    final playing = c.playTake(take);
    await settle();
    await c.toggle();
    expect(c.phase, RecordPhase.recording);
    slow.gate.complete();
    await playing;
    expect(c.playing, isNull);
    await c.stopRecording();
  });

  test('暂停的时候说的不录进去', () async {
    final mic = FakeMic();
    final c = await open(mic);
    await c.toggle();
    mic.push(tone([(1, 0.3)]));
    await settle();
    c.togglePause();
    mic.push(tone([(5, 0.3)]));
    await settle();
    c.togglePause();
    mic.push(tone([(1, 0.3)]));
    await settle();
    expect((await c.stopRecording())!.total, closeTo(2, 0.05));
  });

  test('误按一下就停：不留，说一声，编号不占', () async {
    final mic = FakeMic();
    final c = await open(mic);
    expect(await record(c, mic, tone([(0.1, 0.3)])), isNull);
    expect(c.takes, isEmpty);
    expect(c.notice, contains('太短'));
    expect((await record(c, mic, tone([(1, 0.3)])))!.no, 1);
  });

  test('录着录着麦克风拔了：录到的留着，自动换到还在的麦克风', () async {
    final mic = FakeMic(list: [FakeMic.usb, FakeMic.builtIn]);
    final c = await open(mic);
    await c.connect(FakeMic.usb);
    expect(mic.opened, FakeMic.usb);
    await c.toggle();
    mic.push(tone([(2, 0.3)]));
    await settle();
    mic.unplug(FakeMic.usb);
    await settle();
    expect(c.takes.single.total, closeTo(2, 0.05));
    expect(c.phase, RecordPhase.idle);
    expect(c.notice, contains('断开'));
    expect(c.trouble, isNull);
    expect(mic.opened, FakeMic.builtIn);
  });

  test('没授权、没有麦克风：说清楚，录音键不起作用；允许了自动接上', () async {
    final mic = FakeMic(allow: false);
    final c = await open(mic);
    expect(c.trouble, MicTrouble.denied);
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    mic.allow = true;
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    expect(c.trouble, isNull);

    expect((await open(FakeMic(list: []))).trouble, MicTrouble.none);
  });

  test('Windows 缺“媒体功能”：说清楚，录音键不起作用，关掉面板不出错', () async {
    final mic = FakeMic()..noMedia = true;
    final c = await open(mic);
    expect(c.trouble, MicTrouble.noMedia);
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    expect(mic.opened, isNull);
    // 缺的文件和推迟加载的文件要对得上，漏一个就又会打不开。
    final cmake = File('windows/CMakeLists.txt').readAsStringSync();
    expect(cmake, contains('foreach(dll ${mediaFeatureDlls.join(' ')})'));
    expect(mediaFeatureMissing(const ['没有这个文件.dll']), isTrue);
  });

  test('爆音、太小在这条上标出来', () async {
    final mic = FakeMic();
    final c = await open(mic);
    expect((await record(c, mic, tone([(1, 0.99)])))!.flaw, '有爆音');
    expect((await record(c, mic, tone([(1, 0.02)])))!.flaw, '声音太小');
  });

  test('补录：响度跟着原片那附近，存在原片旁边、编号往后排，原片没动', () async {
    final src = await source();
    final before = File(src).readAsBytesSync();
    final rms = List.generate(
      (12 * kFilterSampleRate / filterHopLength(kFilterSampleRate)).round(),
      (i) => (i * filterHopLength(kFilterSampleRate) / kFilterSampleRate) % 4 < 3 ? 0.354 : 0.0002,
    );
    final mic = FakeMic();
    final denoiser = _CountingDenoiser();
    final c = await open(
      mic,
      denoiser: denoiser,
      target: PatchTarget(
        source: src,
        start: 4,
        end: 7,
        duration: 12,
        text: '这句说错了',
        reference: referenceLevels(rms, start: 4, end: 7),
      ),
    );
    final take = await record(c, mic, tone([(0.5, 0), (2, 0.1), (0.5, 0)]));
    expect(c.gainOf(take!), closeTo(14, 1.5)); // 0.1 → 0.5
    expect(c.denoise, isFalse);
    final one = await c.save(fallback: dir.path, now: DateTime(2026));
    final two = await c.save(fallback: dir.path, now: DateTime(2026));
    expect(one.path, p.join(dir.path, '口播_补录_01.wav'));
    expect(two.path, p.join(dir.path, '口播_补录_02.wav'));
    expect(await peakOf(one.path), closeTo(await peakOf(src), 1.5));
    expect(denoiser.calls, 0);

    c.setMatchLoudness(false);
    final raw = await c.save(fallback: dir.path, now: DateTime(2026));
    expect(await peakOf(raw.path), closeTo(-20, 1));
    c.setDenoise(true);
    await c.save(fallback: dir.path, now: DateTime(2026));
    expect(denoiser.calls, 1);
    expect(File(src).readAsBytesSync(), before);
  });

  test('删掉一条能撤销；剩下的自动选上', () async {
    final mic = FakeMic();
    final c = await open(mic);
    final a = (await record(c, mic, tone([(1, 0.3)])))!;
    final b = (await record(c, mic, tone([(1, 0.3)])))!;
    expect(c.selected, b);
    final at = c.remove(b);
    expect(c.selected, a);
    c.restore(b, at);
    expect(c.takes, [a, b]);
  });

  test('去停顿：成品变短', () async {
    final mic = FakeMic();
    final c = await open(mic);
    final take = (await record(c, mic, tone([(1, 0.3), (2, 0), (1, 0.3)])))!;
    c.setCutPauses(true);
    expect(c.secondsOf(take), lessThan(take.seconds - 1.2));
    final made = await c.save(fallback: dir.path, now: DateTime(2026));
    final info = await executor.probe(made.path);
    expect(info.duration!.inMilliseconds / 1000, closeTo(c.secondsOf(take), 0.08));
  });

  test('关面板：麦克风放掉，临时文件删光', () async {
    final mic = FakeMic();
    final root = Directory(p.join(dir.path, 'own'));
    final c = RecordController(executor: executor, mic: mic, countdownFrom: 0, workRoot: root);
    await c.start();
    await c.toggle();
    mic.push(tone([(1, 0.3)]));
    await settle();
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(mic.disposed, isTrue);
    expect(root.listSync(), isEmpty);
  });

  test('接缝试听：前后各 3 秒接上补录，时长对得上、不留爆点', () async {
    final src = await source();
    final wav = p.join(dir.path, 'take.wav');
    await executor.run(['-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=f=220:d=2:r=48000', wav]);
    final out = p.join(dir.path, 'ctx.wav');
    final r = await executor.run(
      spliceAroundArgs(source: src, take: wav, output: out, cutStart: 4, cutEnd: 7, duration: 12),
    );
    expect(r.ok, isTrue, reason: r.log);
    expect((await executor.probe(out)).duration!.inMilliseconds / 1000, closeTo(8, 0.1));
  });

  test('录一段：录小了自动调到正常音量，关掉就原样存；有一下特别响的也不爆', () async {
    final mic = FakeMic();
    final c = await open(mic);
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    Future<LoudnessStats> saved() async {
      final made = await c.save(fallback: out.path, now: DateTime(2026));
      return parseLoudness((await executor.run(loudnessMeasureArgs(made.path))).log)!;
    }

    await record(c, mic, tone([(1, 0), (3, 0.03), (1, 0)]));
    c.setMatchLoudness(false);
    final raw = await saved();
    expect(raw.integrated, lessThan(-28));
    c.setMatchLoudness(true);
    expect((await saved()).integrated, closeTo(loudnessTarget, 1));
    await record(c, mic, tone([(1, 0), (3, 0.03), (0.02, 0.6), (3, 0.03), (1, 0)]));
    final spiky = await saved();
    expect(spiky.integrated, closeTo(loudnessTarget, 1.2));
    expect(spiky.truePeak, lessThan(-0.5));
  });

  group('意外退出以后', () {
    /// 装成上次没存就退出的：文件夹里有录音，没有人占着锁。
    Future<Directory> left(String name, {String? source, double? start, double seconds = 1}) async {
      final d = Directory(p.join(dir.path, 'work', name))..createSync(recursive: true);
      File(p.join(d.path, 'lock')).createSync();
      File(p.join(d.path, 'session.json')).writeAsStringSync(jsonEncode({'source': ?source, 'start': ?start}));
      File(p.join(d.path, 'take_1.pcm')).writeAsBytesSync(
        Uint8List.sublistView(seconds < 0.1 ? tone([(seconds, 0.3)]) : tone([(0.4, 0), (seconds, 0.3), (0.4, 0)])),
      );
      return d;
    }

    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 100 && !ok(); i++) {
        await settle();
      }
    }

    test('找回上次没存的，能接着录、能存；原来的文件夹清掉', () async {
      final old = await left('take_old');
      final mic = FakeMic();
      final c = await open(mic);
      await until(() => c.leftoverCount > 0);
      expect(c.leftoverCount, 1);
      await c.recover();
      expect(c.leftoverCount, 0);
      expect(c.takes.single.seconds, closeTo(1.3, 0.15));
      expect(old.existsSync(), isFalse);
      expect((await record(c, mic, tone([(1, 0.3)])))!.no, 2);
      c.select(c.takes.first);
      final out = Directory(p.join(dir.path, 'out'))..createSync();
      final made = await c.save(fallback: out.path, now: DateTime(2026));
      expect(File(made.path).existsSync(), isTrue);
    });

    test('找回的时候关了面板：录音还在，下次照样找得回来', () async {
      await left('take_old', seconds: 3);
      final c = RecordController(
        executor: executor,
        mic: FakeMic(),
        countdownFrom: 0,
        workRoot: Directory(p.join(dir.path, 'work')),
      );
      await c.start();
      await until(() => c.leftoverCount > 0);
      final recovering = c.recover();
      c.dispose();
      await recovering;
      await c.closed;
      final again = await open(FakeMic());
      await until(() => again.leftoverCount > 0);
      expect(again.leftoverCount, 1);
      await again.recover();
      expect(again.takes.single.no, 1);
    });

    test('补录只认同一个位置的；正开着的、太短的不算', () async {
      final src = await source();
      await left('take_a', source: src, start: 4);
      await left('take_b', source: src, start: 8);
      await left('take_c', seconds: 0.01);
      PatchTarget at(double s) => PatchTarget(source: src, start: s, end: s + 1, duration: 12);
      final c = await open(FakeMic(), target: at(4));
      await until(() => c.leftoverCount > 0);
      expect(c.leftoverCount, 1);
      final other = await open(FakeMic(), target: at(6));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(other.leftoverCount, 0);
      final free = await open(FakeMic());
      await until(() => free.leftoverCount > 0);
      expect(free.leftoverCount, 2, reason: '自由录音认全部，正开着的两个面板不算');
    });

    test('别的非剪正占着的不碰', () async {
      final d = await left('take_busy');
      final holder = await Process.start('python3', [
        '-c',
        'import fcntl,sys,time\nf=open(sys.argv[1],"a")\nfcntl.lockf(f,fcntl.LOCK_EX)\nprint("ok",flush=True)\ntime.sleep(60)',
        p.join(d.path, 'lock'),
      ]);
      addTearDown(() => holder.kill(ProcessSignal.sigkill));
      await holder.stdout.first;
      final c = await open(FakeMic());
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(c.leftoverCount, 0);
      holder.kill(ProcessSignal.sigkill);
      await holder.exitCode;
      final again = await open(FakeMic());
      await until(() => again.leftoverCount > 0);
      expect(again.leftoverCount, 1, reason: '那边被强制结束了，锁自动松开');
    }, skip: Platform.isWindows);
  });

  test('磁盘快满了不开录；不多时说还能录多久', () async {
    var free = 10 * 1000 * 1000;
    final c = RecordController(
      executor: executor,
      mic: FakeMic(),
      countdownFrom: 0,
      workRoot: Directory(p.join(dir.path, 'full')),
      freeSpace: (_) async => free,
    );
    addTearDown(() async {
      c.dispose();
      await settle();
    });
    await c.start();
    expect(c.notice, contains('磁盘快满了'));
    await c.toggle();
    expect(c.phase, RecordPhase.idle);
    free = 260 * 1000 * 1000;
    await c.toggle();
    expect(c.phase, RecordPhase.recording);
    expect(c.notice, contains('大约还能录 10 分钟'));
  });

  test('问得到磁盘还剩多少', () async {
    expect(await freeDiskBytes(dir.path), greaterThan(1000 * 1000));
    expect(await freeDiskBytes(p.join(dir.path, '没有这个文件夹')), isNull);
  });

  test('AI 调用：给一条录音和时间就换进去，不碰麦克风，响度对齐', () async {
    final src = await source();
    final line = p.join(dir.path, '新的.m4a');
    final made = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', //
      "aevalsrc='0.1*sin(2*PI*660*t)*between(t,0.5,2)':d=2.5:s=44100", line,
    ]);
    expect(made.ok, isTrue, reason: made.log);
    final before = Mic.create;
    Mic.create = () => throw StateError('不该打开麦克风');
    addTearDown(() => Mic.create = before);
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    final tool = AgentTools(() async => EngineService.withExecutor(executor)).all
        .firstWhere((t) => t.name == 'patch_line');
    Future<AgentResult> call(Map<String, Object?> args) => tool.run(
      AgentArgs(tool.params, {'path': src, 'audio': line, 'output_dir': out.path, ...args}),
      AgentJob('1', '补录'),
    );
    final r = await call({'start': 4, 'end': 7});
    expect(p.basename(r.outputs.single), '口播_已补录.mp4');
    expect(r.notes.join(), contains('调大'));
    expect(r.data['result'] as num, closeTo(12 - 3 + (r.data['patch'] as num), 0.6));
    expect(await peakOf(r.outputs.single, from: 4.5, to: 5.2), closeTo(await peakOf(src, to: 2), 1.5));
    final ins = await call({'start': 3.5});
    expect(ins.summary, contains('插进了一句'));
    await expectLater(call({'start': 40}), throwsA(isA<AgentProblem>()));
    await expectLater(call({'start': 4, 'end': 3}), throwsA(isA<AgentProblem>()));
  });
}

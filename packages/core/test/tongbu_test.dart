import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

const sr = kSyncSampleRate;

/// 合成一场“现场声音”：一个个音节（长短、响度、音色都随机）和停顿，像说话。
Float64List scene(double seconds, {int seed = 1}) {
  final rnd = math.Random(seed);
  final n = (seconds * sr).round();
  final out = Float64List(n);
  var t = 0;
  while (t < n) {
    final on = ((0.08 + rnd.nextDouble() * 0.25) * sr).round();
    final amp = 0.1 + rnd.nextDouble() * 0.6;
    final f1 = 300 + rnd.nextDouble() * 900, f2 = 1200 + rnd.nextDouble() * 1800;
    for (var i = 0; i < on && t + i < n; i++) {
      final env = math.sin(math.pi * i / on);
      final s = math.sin(2 * math.pi * f1 * (t + i) / sr) + 0.6 * math.sin(2 * math.pi * f2 * (t + i) / sr);
      out[t + i] = amp * env * (0.7 * s + 0.5 * (rnd.nextDouble() * 2 - 1));
    }
    t += on + ((rnd.nextDouble() < 0.15 ? 0.4 + rnd.nextDouble() * 0.6 : 0.03 + rnd.nextDouble() * 0.2) * sr).round();
  }
  return out;
}

/// 一台设备录到的：从现场第 [from] 秒起录 [seconds] 秒；声音变闷、加回声、加底噪，[drift] 是时钟快慢（录出来长多少倍）。
Float64List record(
  Float64List src,
  double from,
  double seconds, {
  double gain = 0.8,
  double noise = 0.02,
  bool muffled = false,
  double drift = 1,
  int seed = 7,
}) {
  final rnd = math.Random(seed);
  final n = (seconds * drift * sr).round();
  final out = Float64List(n);
  var prev = 0.0;
  for (var i = 0; i < n; i++) {
    final pos = from * sr + i / drift;
    final j = pos.floor(), f = pos - j;
    double at(int k) => k >= 0 && k + 1 < src.length ? src[k] * (1 - f) + src[k + 1] * f : 0.0;
    var x = at(j) + 0.35 * at(j - (0.045 * sr).round());
    if (muffled) x = prev = prev * 0.7 + x * 0.3;
    out[i] = gain * x + noise * (rnd.nextDouble() * 2 - 1);
  }
  return out;
}

Float32List env(Float64List x) {
  final e = SyncEnvelope();
  for (var i = 0; i < x.length; i += 65536) {
    e.add(x.sublist(i, math.min(x.length, i + 65536)));
  }
  return e.close();
}

void main() {
  final src = scene(150);

  test('FFT 和直接算的一样', () {
    final rnd = math.Random(3);
    final re = Float64List.fromList([for (var i = 0; i < 16; i++) rnd.nextDouble()]);
    final im = Float64List(16);
    final x = Float64List.fromList(re);
    syncFft(re, im);
    for (var k = 0; k < 16; k++) {
      var r = 0.0, i = 0.0;
      for (var t = 0; t < 16; t++) {
        r += x[t] * math.cos(2 * math.pi * k * t / 16);
        i -= x[t] * math.sin(2 * math.pi * k * t / 16);
      }
      expect(re[k], closeTo(r, 1e-9));
      expect(im[k], closeTo(i, 1e-9));
    }
    syncFft(re, im, inverse: true);
    for (var t = 0; t < 16; t++) {
      expect(re[t] / 16, closeTo(x[t], 1e-9));
    }
  });

  test('短片段在长录音里找得到位置，细对到 1 毫秒以内', () {
    final mic = record(src, 0, 150, noise: 0.005);
    final clip = record(src, 47.3, 20, muffled: true, noise: 0.04, gain: 0.4);
    final m = syncMatch(env(mic), env(clip))!;
    expect(m.offset, closeTo(47.3, 0.02));
    expect(m.alternative, isNull);
    final map = syncRefine(SyncMemoryAudio(mic), SyncMemoryAudio(clip), m.offset);
    expect(map.a, closeTo(47.3, 0.001));
    expect(map.b, closeTo(1, 0.0005));
  });

  test('只重叠一部分也对得上，前后都行', () {
    final a = record(src, 10, 40);
    final b = record(src, 35, 40, muffled: true, seed: 9);
    final m = syncMatch(env(a), env(b))!;
    expect(m.offset, closeTo(25, 0.02));
    expect(m.overlap, closeTo(15, 0.1));
    final back = syncMatch(env(b), env(a))!;
    expect(back.offset, closeTo(-25, 0.02));
  });

  test('别的场的声音对不上', () {
    final other = record(scene(30, seed: 99), 0, 30);
    expect(syncMatch(env(record(src, 0, 150)), env(other)), isNull);
  });

  test('同一段话说了两遍：标拿不准，给出第二处', () {
    // 现场把第 20~32 秒这段在第 90 秒又原样“说”了一遍。
    final twice = Float64List.fromList(src)..setRange(90 * sr, 102 * sr, src.sublist(20 * sr, 32 * sr));
    final mic = record(twice, 0, 150, noise: 0.005);
    final clip = record(twice, 21, 10, noise: 0.03, seed: 4);
    final m = syncMatch(env(mic), env(clip))!;
    final spots = [m.offset, m.alternative!]..sort();
    expect(spots[0], closeTo(21, 0.02));
    expect(spots[1], closeTo(91, 0.02));
  });

  test('挂时间线：和录音不重叠的片段靠别的机位挂上；录音的时钟快慢测得出来', () {
    // 录音中间停了：两个文件 0~60、70~150；机位 A 拍 40~110；机位 B 的一段 62~68 正好在录音停的时候。
    final files = [
      record(src, 0, 60, noise: 0.004, drift: 1.0002, seed: 1),
      record(src, 70, 80, noise: 0.004, drift: 1.0002, seed: 2),
      record(src, 40, 70, muffled: true, gain: 0.5, noise: 0.03, seed: 3),
      record(src, 62, 6, gain: 0.6, noise: 0.02, seed: 4),
      record(src, 5, 30, gain: 0.6, noise: 0.02, seed: 5),
      record(scene(20, seed: 42), 0, 20, seed: 6), // 别的场的
    ];
    final audio = [for (final f in files) SyncMemoryAudio(f)];
    final video = [false, false, true, true, true, true];
    final edges = syncMatchAll([for (final f in files) env(f)]);
    final layout = syncPlace(audio: audio, video: video, edges: edges);
    expect(layout.reference, 2);
    final truth = [0.0, 70, 40, 62, 5, null];
    for (final (i, t) in truth.indexed) {
      final pl = layout.places[i];
      if (t == null) {
        expect(pl, isNull, reason: '第 $i 个不该对上');
      } else {
        expect(pl!.start, closeTo(t, 0.002), reason: '第 $i 个');
      }
    }
    // 录音录出来长 1.0002 倍：放到时间线上要缩回去。
    expect(layout.places[1]!.scale, closeTo(1 / 1.0002, 0.00005));
    expect(layout.places[3]!.parent, isNot(0));
    expect(layout.places[3]!.parent, isNot(1));
    expect(layout.total([for (final f in files) f.length / sr]), closeTo(150, 0.05));
    // 不要某个文件：它不放进来，别的照样对。
    final without = syncPlace(audio: audio, video: video, edges: edges, dropped: {4});
    expect(without.places[4], isNull);
    expect(without.places[3]!.start, closeTo(62, 0.002));
  });

  test('混进一个毫不相干、又最长的视频：不拿它当起点，原来对得上的照样对上（审查 R07）', () {
    final files = [
      record(src, 10, 12, gain: 0.6, noise: 0.02, seed: 1),
      record(src, 14, 9, gain: 0.6, noise: 0.02, seed: 2),
      record(scene(30, seed: 77), 0, 18, seed: 3), // 别的场的，最长
      record(scene(30, seed: 78), 0, 16, seed: 4), // 另一场，自己一个
    ];
    final audio = [for (final f in files) SyncMemoryAudio(f)];
    final edges = syncMatchAll([for (final f in files) env(f)]);
    final layout = syncPlace(audio: audio, video: [true, true, true, true], edges: edges);
    expect(layout.places[0], isNotNull);
    expect(layout.places[1]!.start - layout.places[0]!.start, closeTo(4, 0.002));
    expect(layout.places[2], isNull);
    expect(layout.places[3], isNull);
  });

  test('拿不准的文件可以换成第二处', () {
    final twice = Float64List.fromList(src)..setRange(90 * sr, 102 * sr, src.sublist(20 * sr, 32 * sr));
    final files = [record(twice, 0, 150, noise: 0.005), record(twice, 21, 10, noise: 0.03, seed: 4)];
    final audio = [for (final f in files) SyncMemoryAudio(f)];
    final edges = syncMatchAll([for (final f in files) env(f)]);
    final first = syncPlace(audio: audio, video: [false, true], edges: edges);
    final pl = first.places[0]!;
    expect(first.places[1]!.unsure || pl.unsure, isTrue);
    final unsure = first.places.indexWhere((p) => p?.unsure ?? false);
    final other = syncPlace(audio: audio, video: [false, true], edges: edges, choices: {unsure: 1});
    final a = first.places[1]!.start - first.places[0]!.start, b = other.places[1]!.start - other.places[0]!.start;
    expect({a.round(), b.round()}, {21, 91});
  });

  test('分设备：子文件夹、机型、文件名开头', () {
    expect(syncDevice(path: '/x/机位1/a.mp4', video: true, folder: '机位1').key, 'dir:机位1');
    final iphone = syncDevice(
      path: '/x/IMG_1.MOV',
      video: true,
      tags: {'com.apple.quicktime.make': 'Apple', 'com.apple.quicktime.model': 'iPhone 15 Pro'},
      width: 1080,
      height: 1920,
    );
    expect(iphone.name, 'iPhone 15 Pro');
    final sony = syncDevice(path: '/x/C0001.MP4', video: true, tags: {'make': 'Sony', 'model': 'ZV-E10'});
    expect(sony.name, 'Sony ZV-E10');
    final a = syncDevice(path: '/x/DSC_0031.MOV', video: true, width: 1920, height: 1080);
    final b = syncDevice(path: '/x/DSC_0032.MOV', video: true, width: 1920, height: 1080);
    final c = syncDevice(path: '/x/IMG_2101.MOV', video: true, width: 1920, height: 1080);
    expect(a.key, b.key);
    expect(a.key, isNot(c.key));
    expect(a.name, isNull);
  });

  test('分行：录音在前；同型号两台叠在一起的拆成两行；没名字的起名', () {
    final lanes = syncLanes([
      (index: 0, key: 'p', name: 'iPhone 15', video: true, start: 0, end: 50),
      (index: 1, key: 'p', name: 'iPhone 15', video: true, start: 10, end: 40),
      (index: 2, key: 'p', name: 'iPhone 15', video: true, start: 60, end: 90),
      (index: 3, key: 'm', name: null, video: false, start: 0, end: 100),
      (index: 4, key: 'd', name: null, video: true, start: 5, end: 20),
    ]);
    expect([for (final l in lanes) l.name], ['录音', 'iPhone 15', '机位 A', 'iPhone 15 2']);
    expect(lanes[1].files, [0, 2]);
    expect(lanes[3].files, [1]);
  });

  test('同一个子文件夹里录音和视频分开成行，录音那行叫“名字 录音”（审查 R05）', () {
    final lanes = syncLanes([
      (index: 0, key: '相机', name: '相机', video: false, start: 0, end: 30),
      (index: 1, key: '相机', name: '相机', video: true, start: 2, end: 14),
      (index: 2, key: '手机', name: '手机', video: true, start: 5, end: 14),
    ]);
    expect([for (final l in lanes) (l.name, l.video)], [('相机 录音', false), ('相机', true), ('手机', true)]);
  });

  test('出的文件名不互相重名、不和拼屏重名，换掉怪字符后也去重（审查 R06）', () {
    final names = syncOutputNames(const [
      SyncLane('对齐检查', true, []),
      SyncLane('A?B', true, []),
      SyncLane('A_B', true, []),
      SyncLane('手机', true, []),
      SyncLane('手机 2', true, []),
      SyncLane('手机', true, []),
      SyncLane('录音', false, []),
    ]);
    expect(names, ['对齐检查 2.mp4', 'A_B.mp4', 'A_B 2.mp4', '手机.mp4', '手机 2.mp4', '手机 3.mp4', '录音.wav']);
    expect(names.toSet(), hasLength(names.length));
    expect(names, isNot(contains(syncCheckName)));
  });

  test('一行排成空、片段、空……长度加起来正好是整条时间线', () {
    final segs = syncSegments(
      [
        (start: 2.0, duration: 10.0),
        (start: 30.0, duration: 5.0),
        (start: 11.0, duration: 4.0), // 和第一段叠了 1 秒：第一段截到 11 秒
      ],
      fps: 30000 / 1001,
      total: 40,
    );
    expect([for (final s in segs) s.clip], [null, 0, 2, null, 1, null]);
    final frames = segs.fold(0, (s, x) => s + x.frames), samples = segs.fold(0, (s, x) => s + x.samples);
    expect(frames, (40 * 30000 / 1001).round());
    expect(samples, (frames * 48000 * 1001 / 30000).round());
    expect(segs[1].frames, (11 * 30000 / 1001).round() - (2 * 30000 / 1001).round());
  });

  test('滤镜：空着的用黑屏静音，片段补齐到正好的帧数；录音按时钟加快', () {
    final segs = syncSegments([(start: 1.0, duration: 2.0)], fps: 30, total: 4);
    final f = syncVideoLaneFilter(
      segs,
      [(hasAudio: true, pre: null, tempo: 1.0)],
      width: 1080,
      height: 1920,
      fps: '30',
    );
    expect(f, contains('color=c=black:s=1080x1920:r=30,trim=end_frame=30'));
    expect(f, contains('[0:v]setpts=PTS-STARTPTS,fps=30'));
    expect(f, contains('trim=end_frame=60'));
    expect(f, contains('concat=n=3:v=1:a=1[v][a]'));
    final a = syncAudioLaneFilter(syncSegments([(start: 0.0, duration: 2.0)], fps: 48000, total: 3), [
      (hasAudio: true, pre: null, tempo: 1.0002),
    ]);
    expect(a, contains('asetrate=48009.6000,aresample=48000'));
    expect(a, contains('atrim=end_sample=96000'));
    final check = syncCheckFilter(
      names: ['iPhone 15', '机位 A', '录:音'],
      recording: [
        [(0, 10)],
        [],
        [(2, 3)],
      ],
      portrait: true,
      font: '/f.ttc',
    );
    expect(check, contains('xstack=inputs=3:layout=0_0|360_0|720_0'));
    expect(check, contains("text='录 音'"));
    expect(check, contains("enable='not(0)'"));
  });
}

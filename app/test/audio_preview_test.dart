import 'dart:io';

import 'package:feijian/src/services/audio_preview.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 真的放出来（音量压到听不见）。录音存的是 24 位 WAV，“连原片一起听”是 16 位，两种都得放得了。
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('试听 测试_'));
  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    dir.deleteSync(recursive: true);
  });

  for (final codec in ['pcm_s24le', 'pcm_s16le']) {
    test('$codec：从头放到尾，不会一点就停；能中途停', () async {
      final executor = (await EngineService.create()).executor!;
      final wav = p.join(dir.path, '录音 $codec.wav');
      final made = await executor.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=440:d=1.2', '-af', 'volume=-80dB', //
        '-ar', '48000', '-ac', '1', '-c:a', codec, '-rf64', 'auto', wav,
      ]);
      expect(made.ok, isTrue, reason: made.log);
      final clock = Stopwatch()..start();
      final playing = await AudioPreview.start(wav, seconds: 1.2);
      expect(await playing.done, isTrue);
      expect(clock.elapsedMilliseconds, greaterThan(1100));

      clock.reset();
      final second = await AudioPreview.start(wav, seconds: 1.2);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      second.stop();
      expect(await second.done, isTrue);
      expect(clock.elapsedMilliseconds, lessThan(1000));
    }, skip: Platform.isLinux);
  }

  test('放不出来要说：文件没了', () async {
    final playing = await AudioPreview.start(p.join(dir.path, '没有.wav'), seconds: 1);
    expect(await playing.done, isFalse);
  }, skip: Platform.isLinux);
}

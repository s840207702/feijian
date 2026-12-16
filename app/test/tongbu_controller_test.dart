import 'dart:io';

import 'package:feijian/src/features/tongbu/tongbu_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 机位：停止、出不成时只收自己出的，你放进导出文件夹的东西都留着（2026-12-15 复审 B13）。用真实的 ffmpeg 对齐、出片。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp, base;
  late TongbuController c;
  late TongbuScan scan;
  String? skip;

  setUp(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg';
      return;
    }
    tmp = Directory.systemTemp.createTempSync('tongbu_controller_');
    base = Directory(p.join(tmp.path, 'out'))..createSync();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    // 忽高忽低、时有时无的声音，两台对得上。
    const sound =
        r'aevalsrc=0.6*sin(2*PI*(400*t+90*sin(3.1*t)+60*sin(7.7*t)))*gt(sin(5.3*t)+sin(8.9*t)\,0.2)'
        r'+0.2*sin(2*PI*(1300*t+200*sin(2.3*t)))*gt(sin(3.7*t)\,0.1):s=16000:d=14';
    Future<String> clip(String name, double from, double seconds) async {
      final out = p.join(tmp.path, name);
      final r = await executor.run([
        '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=25:d=$seconds', '-f', 'lavfi', '-i', sound, //
        '-filter_complex', '[1:a]atrim=start=$from,asetpts=PTS-STARTPTS[a]', '-map', '0:v', '-map', '[a]', //
        '-t', '$seconds', '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      return out;
    }

    c = TongbuController(EngineService.withExecutor(executor), workDir: tmp, outputBase: () => base.path);
    scan = (await c.analyze(
      await TongbuController.collect([await clip('A.mp4', 0, 12), await clip('B.mp4', 1.5, 9)]),
    ))!;
    expect(scan.placedCount, 2);
  });

  tearDown(() {
    if (skip != null) return;
    c.dispose();
    tmp.deleteSync(recursive: true);
  });

  Directory folder() => base.listSync().whereType<Directory>().single;
  List<String> names() =>
      [for (final e in folder().listSync(recursive: true)) p.relative(e.path, from: folder().path)]..sort();

  test('第一台出完、第二台正在出时停：你放进去的文档、子文件夹、换掉的同名成品都留着', () async {
    if (skip != null) return markTestSkipped(skip!);
    var done = false;
    c.addListener(() {
      if (done || !c.running || !(c.status ?? '').contains('2/3')) return;
      done = true;
      final made = folder().listSync().whereType<File>().firstWhere(
        (f) => !p.basename(f.path).startsWith(writingPrefix),
      );
      made.writeAsStringSync('你换掉的');
      File(p.join(folder().path, '拍摄笔记.txt')).writeAsStringSync('KEEP');
      File(p.join(folder().path, '.隐藏.txt')).writeAsStringSync('KEEP');
      Directory(p.join(folder().path, '子文件夹')).createSync();
      c.cancel();
    });
    final r = await c.run(scan);
    expect((r.cancelled, done), (true, true));
    final left = names();
    expect(left, hasLength(4), reason: '$left');
    expect(left, containsAll(['.隐藏.txt', '子文件夹', '拍摄笔记.txt']));
    expect(File(p.join(folder().path, '拍摄笔记.txt')).readAsStringSync(), 'KEEP');
  });

  test('没放别的东西：停了以后连自己新建的文件夹一起收走', () async {
    if (skip != null) return markTestSkipped(skip!);
    c.addListener(() {
      if (c.running && (c.status ?? '').contains('2/3')) c.cancel();
    });
    expect((await c.run(scan)).cancelled, isTrue);
    expect(base.listSync(), isEmpty);
  });

  test('一份都没出成：说明原因，放进去的文件照样留着', () async {
    if (skip != null) return markTestSkipped(skip!);
    var put = false;
    c.addListener(() {
      if (put || !c.running || base.listSync().isEmpty) return;
      put = true;
      File(p.join(folder().path, '拍摄笔记.txt')).writeAsStringSync('KEEP');
      for (final n in ['A.mp4', 'B.mp4']) {
        File(p.join(tmp.path, n)).deleteSync();
      }
    });
    final r = await c.run(scan);
    expect((r.cancelled, r.files.length), (false, 0));
    expect(r.errors, isNotEmpty);
    expect(names(), ['拍摄笔记.txt']);
  });
}

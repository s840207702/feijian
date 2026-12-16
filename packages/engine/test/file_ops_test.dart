import 'dart:io';

import 'package:feijian_core/feijian_core.dart' show writingPrefix;
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 挪文件、交成品：绝不覆盖别的文件，失败不留多余的副本（2026-12-15 复审 B04、B05、W06）。
void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('file_ops_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  File file(String name, String text) => File(p.join(tmp.path, name))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);
  List<String> names([String dir = '']) =>
      [for (final e in Directory(p.join(tmp.path, dir)).listSync()) p.basename(e.path)]..sort();

  test('改名：目标已有文件（只差大小写也算）就失败，两边都不动', () {
    final a = file('a.txt', 'A');
    file('B.txt', 'KEEP');
    expect(() => renameNoReplace(a.path, p.join(tmp.path, 'b.txt')), throwsA(isA<PathExistsException>()));
    expect(a.readAsStringSync(), 'A');
    expect(File(p.join(tmp.path, 'B.txt')).readAsStringSync(), 'KEEP');
    renameNoReplace(a.path, p.join(tmp.path, '中文 名字.txt'));
    expect(names(), ['B.txt', '中文 名字.txt']);
    expect(() => renameNoReplace(a.path, p.join(tmp.path, 'c.txt')), throwsA(isA<PathNotFoundException>()));
    expect(
      () => renameNoReplace(p.join(tmp.path, 'B.txt'), p.join(tmp.path, '没有的文件夹', 'c.txt')),
      throwsA(isA<FileSystemException>()),
    );
    expect(names(), ['B.txt', '中文 名字.txt']);
  });

  test('交成品：名字被占了就加序号，返回真正的位置', () async {
    file('src.wav', 'KEEP');
    final first = await commitFile(file('t1.wav', '1').path, p.join(tmp.path, 'src.wav'));
    final second = await commitFile(file('t2.wav', '2').path, p.join(tmp.path, 'src.wav'));
    expect([p.basename(first), p.basename(second)], ['src_2.wav', 'src_3.wav']);
    expect(File(p.join(tmp.path, 'src.wav')).readAsStringSync(), 'KEEP');
    expect(names(), ['src.wav', 'src_2.wav', 'src_3.wav']);
    await expectLater(
      commitFile(p.join(tmp.path, '没写出来.wav'), p.join(tmp.path, 'x.wav')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('做成品：写的时候出现的同名文件不动；出错只清自己的', () async {
    final out = p.join(tmp.path, '片子.mp4');
    final saved = await writeOutput(out, (temp) async {
      File(temp).writeAsStringSync('成品');
      File(out).writeAsStringSync('KEEP');
    });
    expect(
      (p.basename(saved), File(saved).readAsStringSync(), File(out).readAsStringSync()),
      ('片子_2.mp4', '成品', 'KEEP'),
    );
    await expectLater(
      writeOutput(out, (temp) async {
        File(temp).writeAsStringSync('半截');
        throw StateError('停了');
      }),
      throwsStateError,
    );
    expect(names(), ['片子.mp4', '片子_2.mp4']);
  });

  test('取消时收拾：只删自己做的、没被换过的', () async {
    final made = MadeFiles();
    for (final n in ['a', 'b', 'c']) {
      made.add(file('$n.mp4', n).path);
    }
    file('笔记.txt', 'KEEP');
    file('b.mp4', '用户换成了别的');
    File(p.join(tmp.path, 'c.mp4')).deleteSync();
    await made.deleteAll();
    expect(names(), ['b.mp4', '笔记.txt']);
  });

  test('临时文件名：同一个文件夹、扩展名不变、每次不同', () {
    final a = writingPath('/x/片子.MP4'), b = writingPath('/x/片子.MP4');
    expect(p.dirname(a), '/x');
    expect(p.extension(a), '.MP4');
    expect(p.basename(a), startsWith(writingPrefix));
    expect(a, isNot(b));
  });

  test('很长的路径也能挪', () {
    final dir = p.joinAll([tmp.path, for (var i = 0; i < 8; i++) '很长的文件夹名字很长的文件夹名字$i$i$i$i$i$i$i$i']);
    Directory(dir).createSync(recursive: true);
    final a = File(p.join(dir, 'a.txt'))..writeAsStringSync('A');
    renameNoReplace(a.path, p.join(dir, 'b.txt'));
    expect(File(p.join(dir, 'b.txt')).readAsStringSync(), 'A');
    expect(isHiddenPath(p.join(dir, 'b.txt')), isFalse);
  });

  test('同一个文件：大小写不同、硬链接都认得；内容一样的两个文件不算', () {
    final a = file('Clip.mp4', 'A');
    file('other.mp4', 'A');
    expect(isSameFile(a.path, p.join(tmp.path, 'clip.mp4')), isTrue);
    expect(isSameFile(a.path, p.join(tmp.path, 'other.mp4')), isFalse);
    if (!Platform.isWindows) {
      final link = Link(p.join(tmp.path, '链接.mp4'))..createSync(a.path);
      expect(isSameFile(a.path, link.path), isTrue);
      expect(Process.runSync('ln', [a.path, p.join(tmp.path, '硬链接.mp4')]).exitCode, 0);
      expect(isSameFile(a.path, p.join(tmp.path, '硬链接.mp4')), isTrue);
    }
    expect(isSameFile(a.path, p.join(tmp.path, '没有.mp4')), isFalse);
  });

  test('跨盘：复制过去再删原来的；目标已有文件时两边都不动、不留临时文件', () async {
    final (other, close) = await _otherVolume(tmp);
    if (other == null) return markTestSkipped('没有第二个盘');
    try {
      final a = file('a.bin', 'A' * 200000);
      await moveFile(a.path, p.join(other, 'a.bin'));
      expect(a.existsSync(), isFalse);
      expect(File(p.join(other, 'a.bin')).lengthSync(), 200000);
      final b = file('a.bin', 'B');
      await expectLater(moveFile(b.path, p.join(other, 'a.bin')), throwsA(isA<PathExistsException>()));
      expect(b.readAsStringSync(), 'B');
      expect(File(p.join(other, 'a.bin')).lengthSync(), 200000);
      // 在那个盘里面改名，也不覆盖（U 盘格式不支持“不覆盖地改名”，走占位的办法）。
      final c = File(p.join(other, 'c.bin'))..writeAsStringSync('C');
      expect(() => renameNoReplace(c.path, p.join(other, 'a.bin')), throwsA(isA<PathExistsException>()));
      renameNoReplace(c.path, p.join(other, 'd.bin'));
      expect(File(p.join(other, 'd.bin')).readAsStringSync(), 'C');
      expect(
        [for (final e in Directory(other).listSync()) p.basename(e.path)].where((n) => !n.startsWith('.')),
        unorderedEquals(['a.bin', 'd.bin']),
      );
    } finally {
      await close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('原文件不让动时：报错，原文件还在，不留副本', () async {
    final a = file('in/a.mp4', 'A');
    final out = Directory(p.join(tmp.path, 'out'))..createSync();
    Process? lock;
    if (Platform.isWindows) {
      // 允许读、不允许挪和删，像播放器正开着一样。
      lock = await Process.start(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r"$s=[IO.File]::Open($env:LOCK,'Open','Read','Read'); [Console]::WriteLine('ready'); Start-Sleep -Seconds 60",
        ],
        environment: {'LOCK': a.path},
      );
      await lock.stdout.first;
    } else {
      await Process.run('chflags', ['uchg', a.path]);
    }
    try {
      for (var i = 0; i < 2; i++) {
        await expectLater(
          moveFile(a.path, p.join(out.path, 'a.mp4')),
          throwsA(isA<FileSystemException>().having(fileProblem, '原因', isNot(contains('没有这个')))),
        );
      }
      expect(out.listSync(), isEmpty);
      expect(a.existsSync(), isTrue);
    } finally {
      if (lock != null) {
        lock.kill();
        await lock.exitCode;
      } else {
        await Process.run('chflags', ['nouchg', a.path]);
      }
    }
    await moveFile(a.path, p.join(out.path, 'a.mp4'));
    expect(names('out'), ['a.mp4']);
  }, skip: Platform.isLinux);
}

/// 另一个盘上的临时文件夹：Mac 上临时挂一个 U 盘格式（exFAT）的小映像，Windows 上用别的盘符。
Future<(String?, Future<void> Function())> _otherVolume(Directory tmp) async {
  if (Platform.isMacOS) {
    final image = p.join(tmp.path, 'disk.dmg'), mount = p.join(tmp.path, 'disk');
    await Process.run('hdiutil', ['create', '-size', '8m', '-fs', 'ExFAT', '-volname', 'FJTEST', image]);
    final on = await Process.run('hdiutil', ['attach', '-nobrowse', '-mountpoint', mount, image]);
    if (on.exitCode != 0) return (null, () async {});
    return (
      mount,
      () async {
        await Process.run('hdiutil', ['detach', '-force', mount]);
      },
    );
  }
  if (Platform.isWindows) {
    final here = p.rootPrefix(tmp.path).toLowerCase();
    for (final d in ['C', 'D', 'E', 'F']) {
      if (here.startsWith(d.toLowerCase()) || !Directory('$d:\\').existsSync()) continue;
      try {
        final dir = Directory('$d:\\').createTempSync('fj_ops_');
        return (dir.path, () async => dir.deleteSync(recursive: true));
      } on FileSystemException {
        // 这个盘写不了（光驱之类），看下一个。
      }
    }
  }
  return (null, () async {});
}

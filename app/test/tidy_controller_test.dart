import 'dart:io';

import 'package:feijian/src/features/tidy/tidy_controller.dart';
import 'package:feijian/src/features/tidy/tidy_scanner.dart';
import 'package:feijian/src/features/tidy/tidy_sheet.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 整理真的挪文件（2026-12-15 复审 B02～B04、B09、B10、W05～W08）：不覆盖、不把唯一的原件送进待删、
/// 没挪成的说清楚、撤销如实说。全在临时文件夹里，废纸篓换成假的。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp, root;
  final thrown = <String>[]; // 假的废纸篓收到的

  setUp(() {
    tmp = Directory(Directory.systemTemp.createTempSync('tidy_controller_').resolveSymbolicLinksSync());
    root = Directory(p.join(tmp.path, 'Downloads'))..createSync();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    DesktopPaths.suppressAutoReveal = true;
    thrown.clear();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  TidyController tidy([String? at]) {
    final c = TidyController(
      TidyScanner(
        executor,
        roots: [at ?? root.path],
        workDir: tmp,
        cacheFile: p.join(tmp.path, 'cache.json'),
        vadModel: p.join(tmp.path, 'off'),
      ),
      client: () async => null,
      toTrash: (paths) async {
        thrown.addAll(paths);
        for (final f in paths) {
          File(f).deleteSync();
        }
      },
    );
    addTearDown(c.dispose);
    return c;
  }

  /// 假的素材：只看文件内容，不解码画面。
  File make(String rel, String text, {String? dir}) => File(p.join(dir ?? root.path, rel))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);

  TidyFile info(File f, {int minute = 0, String? hash}) => TidyFile(
    path: f.path,
    root: p.dirname(f.path),
    size: f.lengthSync(),
    added: DateTime(2026, 12, 15, 12, minute),
    quick: hash ?? f.readAsStringSync(),
  )..full = hash ?? f.readAsStringSync();

  TidyPlan plan(List<TidyFile> files, {String folder = '测试', List<TidyFile> others = const []}) =>
      tidyPlan(TidyBatch(files), [...others, ...files])..folder = folder;

  List<String> inTrash(TidyController c) {
    final d = Directory(c.trashDir);
    return d.existsSync() ? ([for (final e in d.listSync()) p.basename(e.path)]..sort()) : [];
  }

  group('不覆盖', () {
    test('待删里只差大小写的两份都在，撤销都回到原处、内容不变', () async {
      final a = make('Clip.mp4', 'AAA', dir: p.join(root.path, '甲')),
          b = make('clip.mp4', 'BBB', dir: p.join(root.path, '乙'));
      final ka = make('留甲.mp4', 'AAA'), kb = make('留乙.mp4', 'BBB');
      final c = tidy();
      final r = await c.run(plan([info(a), info(b, minute: 1)], others: [info(ka), info(kb)]), refreshAfter: false);
      expect(r.trashCount, 2);
      expect(inTrash(c), hasLength(2));
      final u = await c.undo();
      expect(u.complete, isTrue);
      expect([a.readAsStringSync(), b.readAsStringSync()], ['AAA', 'BBB']);
      expect(Directory(c.dest).existsSync(), isFalse, reason: '新建的空文件夹一起收走');
    });

    test('你挑的两组很像的，不留的那两份只差大小写也都在', () async {
      final a = make('Clip.mp4', 'A', dir: p.join(root.path, '甲')), a2 = make('other1.mp4', 'A2');
      final b = make('clip.mp4', 'B', dir: p.join(root.path, '乙')), b2 = make('other2.mp4', 'B2');
      final files = [
        for (final (i, f) in [a, a2, b, b2].indexed) info(f, minute: i),
      ];
      final pl = plan(files)
        ..pairs = [TidyPair(files[0], files[1], keep: files[1]), TidyPair(files[2], files[3], keep: files[3])];
      final c = tidy();
      final r = await c.run(pl, refreshAfter: false);
      expect((r.keptCount, r.trashCount, inTrash(c).length), (2, 2, 2));
      expect((await c.undo()).complete, isTrue);
      expect([a, a2, b, b2].map((f) => f.readAsStringSync()), ['A', 'A2', 'B', 'B2']);
    });

    test('待删里早就有同名的：新来的加序号，原来那份不动', () async {
      final a = make('a.mp4', '新的'), keep = make('留.mp4', '新的', dir: p.join(root.path, '素材'));
      final c = tidy();
      final old = make('A.mp4', '以前的', dir: c.trashDir);
      final r = await c.run(plan([info(a)], others: [info(keep)]), refreshAfter: false);
      expect(p.basename(r.moves.single.to), 'a 2.mp4');
      expect(old.readAsStringSync(), '以前的');
    });
  });

  group('唯一的原件不进待删', () {
    test('预览以后另一份被移走、改过、变成同一个文件：原件留在原处，说明原因；另一份回来了能再试', () async {
      for (final how in ['移走', '改过', '同一个']) {
        final a = make('$how.mp4', 'SAME'), keep = make('$how-留.mp4', 'SAME', dir: p.join(root.path, '素材'));
        final c = tidy();
        final pl = plan([info(a)], others: [info(keep)]);
        expect(pl.dups, hasLength(1));
        switch (how) {
          case '移走':
            keep.deleteSync();
          case '改过':
            keep.writeAsStringSync('SAMX');
          default:
            keep.deleteSync();
            Link(keep.path).createSync(a.path);
        }
        final r = await c.run(pl, refreshAfter: false);
        expect(a.readAsStringSync(), 'SAME', reason: how);
        expect((r.moves.length, r.failed.length, c.trashInfo().$1), (0, 1, 0), reason: how);
        expect(r.failed.single.reason, contains('要留的那份'));
        expect(Directory(c.dest).existsSync(), isFalse, reason: '$how：什么都没挪，不留空文件夹');
        if (how == '移走') {
          keep.writeAsStringSync('SAME');
          final again = (await c.retryFailed())!;
          expect((again.trashCount, again.failed.length), (1, 0));
          expect((await c.undo()).complete, isTrue);
        }
      }
    }, skip: Platform.isWindows ? '建链接要管理员权限' : null);

    test('你挑的很像的：要留的那份不见了，不留的那份也不动', () async {
      final a = make('一版.mp4', '1'), b = make('二版.mp4', '2');
      final files = [info(a), info(b, minute: 1)];
      final pl = plan(files)..pairs = [TidyPair(files[0], files[1], keep: files[1])];
      b.deleteSync();
      final r = await tidy().run(pl, refreshAfter: false);
      expect(a.existsSync(), isTrue);
      expect(r.moves, isEmpty);
      expect(r.failed, hasLength(2));
    });

    test('同一批里留的那份先挪进文件夹，多的那份照样进待删', () async {
      final a = make('IMG_1.jpg', 'X'), b = make('IMG_1 2.jpg', 'X');
      final c = tidy();
      final r = await c.run(plan([info(a), info(b)]), refreshAfter: false);
      expect((r.keptCount, r.trashCount, r.failed.length), (1, 1, 0));
      expect((await c.undo()).complete, isTrue);
    });

    test('扫到过的文件再拖进来，路径写法不一样（大小写、斜杠、盘符）：不算重复', () async {
      if (await executor.version() == null) return markTestSkipped('找不到 ffmpeg');
      final clip = p.join(root.path, 'Clip.wav');
      final r = await executor.run(['-v', 'error', '-f', 'lavfi', '-i', 'sine=d=1', clip]);
      expect(r.ok, isTrue, reason: r.log);
      final spellings = [
        p.join(root.path, 'clip.wav'),
        p.join(tmp.path, 'DOWNLOADS', 'Clip.wav'),
        '${root.path}${p.separator}${p.separator}Clip.wav',
        if (Platform.isWindows) ...[
          clip.replaceAll(r'\', '/'),
          clip[0] == clip[0].toUpperCase()
              ? clip[0].toLowerCase() + clip.substring(1)
              : clip[0].toUpperCase() + clip.substring(1),
        ],
      ];
      for (final s in spellings) {
        final c = tidy();
        await c.refresh();
        expect(c.files, hasLength(1));
        final pl = (await c.planDropped([s, clip]))!;
        expect((pl.batch.files.length, pl.dups.length, pl.pairs.length), (1, 0, 0), reason: s);
        final done = await c.run(pl, refreshAfter: false);
        expect((done.keptCount, done.trashCount), (1, 0), reason: s);
        expect((await c.undo()).complete, isTrue, reason: s);
        expect(File(clip).existsSync(), isTrue);
      }
    });
  });

  group('理好的不和待删的混', () {
    test('文件夹名填“待删”“待删.”：换成“待删 2”，清空时没有它', () async {
      for (final name in ['待删', '待删.', ' .待删. ']) {
        final a = make('a.mp4', 'A');
        final c = tidy();
        final pl = plan([info(a)], folder: name);
        expect(p.basename(c.destFor(pl)), '待删 2');
        final r = await c.run(pl, refreshAfter: false);
        expect((p.basename(r.folder), r.keptCount, c.trashInfo().$1), ('待删 2', 1, 0));
        expect((await c.undo()).complete, isTrue);
      }
    });

    test('清空只收普通文件：隐藏文件、快捷方式、子文件夹都留着；撤销时说清楚哪些是清空的', () async {
      final a = make('a.mp4', 'A'), a2 = make('a 2.mp4', 'A');
      final c = tidy();
      await c.run(plan([info(a), info(a2)]), refreshAfter: false);
      make('.隐藏.txt', 'x', dir: c.trashDir);
      make('别的.lnk', 'x', dir: c.trashDir);
      make('里面.txt', 'x', dir: p.join(c.trashDir, '子文件夹'));
      if (Platform.isWindows) {
        for (final (n, flag) in [('note.txt', '+H'), ('sys.ini', '+S')]) {
          final f = make(n, 'x', dir: c.trashDir);
          expect((await Process.run('attrib.exe', [flag, f.path])).exitCode, 0);
        }
      }
      expect(c.trashInfo().$1, 1);
      expect(await c.clearTrash(), 1);
      expect(thrown.map(p.basename), ['a 2.mp4']);
      expect(
        inTrash(c),
        containsAll([
          '.隐藏.txt',
          '别的.lnk',
          '子文件夹',
          if (Platform.isWindows) ...['note.txt', 'sys.ini'],
        ]),
      );
      final u = await c.undo();
      expect((u.restored, u.cleared.length, u.missing.length, u.complete), (1, 1, 0, false));
      expect(a.readAsStringSync(), 'A');
    });
  });

  group('挪不动的', () {
    test('正被别的软件打开：连试两次都不留多余的副本，原件不变；放开后再试就成，能撤销', () async {
      final a = make('a.mp4', 'A'), b = make('b.mp4', 'B');
      final c = tidy();
      Process? lock;
      if (Platform.isWindows) {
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
      var r = await c.run(plan([info(a), info(b, minute: 1)]), refreshAfter: false);
      expect((r.moves.length, r.failed.length), (1, 1));
      expect(p.basename(r.failed.single.task.from), 'a.mp4');
      r = (await c.retryFailed())!;
      expect((r.moves.length, r.failed.length), (1, 1));
      expect(Directory(c.dest).listSync(recursive: true).whereType<File>(), hasLength(1));
      expect(a.existsSync(), isTrue);
      if (lock != null) {
        lock.kill();
        await lock.exitCode;
      } else {
        await Process.run('chflags', ['nouchg', a.path]);
      }
      r = (await c.retryFailed())!;
      expect((r.moves.length, r.failed.length), (2, 0));
      expect((await c.undo()).complete, isTrue);
      expect([a.readAsStringSync(), b.readAsStringSync()], ['A', 'B']);
    });

    test('撤了一半再撤：占位的挪开后回来了，找不到的仍然算没回来', () async {
      final a = make('a.mp4', 'A'), b = make('b.mp4', 'B'), d = make('c.mp4', 'C');
      final c = tidy();
      final r = await c.run(plan([info(a), info(b, minute: 1), info(d, minute: 2)]), refreshAfter: false);
      a.writeAsStringSync('占位');
      File(r.moves[1].to).deleteSync();
      final first = await c.undo();
      expect((first.restored, first.occupied.length, first.missing.length), (1, 1, 1));
      expect(a.readAsStringSync(), '占位', reason: '不覆盖');
      a.deleteSync();
      final second = await c.undo();
      expect((second.restored, second.occupied.length, second.missing.length, second.complete), (2, 0, 1, false));
      expect(a.readAsStringSync(), 'A');
      expect(c.last, isNull);
    });

    test('全部整理：有一批没挪成，别的照样理好，合成一个记录一起撤', () async {
      final a = make('a.mp4', 'A'), b = make('b.mp4', 'B');
      final c = tidy();
      c.files = [info(a), info(b, minute: 1)];
      c.batches = [
        for (final f in c.files) TidyBatch([f]),
      ];
      b.deleteSync();
      final r = await c.runAll();
      expect((r.moves.length, r.failed.length), (1, 1));
      expect(r.failed.single.reason, contains('找不到'));
      expect((await c.undo()).complete, isTrue);
      expect(a.readAsStringSync(), 'A');
    });
  });

  group('面板', () {
    Future<void> tap(WidgetTester tester, TidyController c, String key) async {
      await tester.runAsync(() async {
        await tester.tap(find.byKey(ValueKey(key)));
        for (var n = 0; n < 300; n++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          if (n > 3 && !c.moving && !c.scanning) break;
        }
      });
      await tester.pumpAndSettle();
    }

    Future<TidyController> open(WidgetTester tester, List<File> files) async {
      tester.view
        ..physicalSize = const Size(840, 780)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = tidy();
      final pl = plan([for (final (i, f) in files.indexed) info(f, minute: i)]);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: TidySheet(controller: c, plan: pl),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('有没挪成的：写清楚哪个、为什么，挪好的能撤销，能再试一次', (tester) async {
      final a = make('一.wav', 'A'), b = make('二.wav', 'B');
      final c = await open(tester, [a, b]);
      b.deleteSync();
      await tap(tester, c, 'tidy-run');
      expect(find.text('理好了 1 个，1 个没挪成'), findsOneWidget);
      expect(find.text('二.wav'), findsOneWidget);
      expect(find.textContaining('找不到这个文件了'), findsOneWidget);
      expect(find.byKey(const ValueKey('tidy-undo')), findsOneWidget);
      b.writeAsStringSync('B');
      await tap(tester, c, 'tidy-retry');
      expect(find.text('理好了 2 个'), findsOneWidget);
      expect(find.byKey(const ValueKey('tidy-failed')), findsNothing);
      await tap(tester, c, 'tidy-undo');
      expect(find.text('撤销了，文件都回到了原处'), findsOneWidget);
      expect([a.readAsStringSync(), b.readAsStringSync()], ['A', 'B']);
    });

    testWidgets('一个都没挪成：说还在原处，没有撤销', (tester) async {
      final a = make('一.wav', 'A');
      final c = await open(tester, [a]);
      a.deleteSync();
      await tap(tester, c, 'tidy-run');
      expect(find.text('1 个都没挪成，还在原处'), findsOneWidget);
      expect(find.byKey(const ValueKey('tidy-undo')), findsNothing);
      expect(find.byKey(const ValueKey('tidy-retry')), findsOneWidget);
    });

    testWidgets('撤销时同时有被占位和找不到的：两条都写，再撤一次不说“都回来了”', (tester) async {
      final a = make('一.wav', 'A'), b = make('二.wav', 'B');
      final c = await open(tester, [a, b]);
      await tap(tester, c, 'tidy-run');
      a.writeAsStringSync('占位');
      File(c.last!.moves.last.to).deleteSync();
      await tap(tester, c, 'tidy-undo');
      expect(tester.takeException(), isNull);
      expect(find.textContaining('同名文件'), findsOneWidget);
      expect(find.textContaining('找不到'), findsOneWidget);
      a.deleteSync();
      await tap(tester, c, 'tidy-undo');
      expect(find.text('撤销了，1 个回到了原处'), findsOneWidget);
      expect(find.textContaining('文件都回到了原处'), findsNothing);
      expect(find.byKey(const ValueKey('tidy-undo')), findsNothing, reason: '没有能再撤的了');
    });

    testWidgets('文件夹名填成“待删”：框里马上换成真正会用的名字', (tester) async {
      final c = await open(tester, [make('一.wav', 'A')]);
      await tester.enterText(find.byKey(const ValueKey('tidy-folder')), '待删.');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('待删 2'), findsOneWidget);
      await tap(tester, c, 'tidy-run');
      expect(p.basename(c.last!.folder), '待删 2');
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/app_update.dart';
import 'package:feijian/src/services/app_updater.dart';
import 'package:feijian/src/services/update_patch.dart';
import 'package:feijian/src/shell/update_ui.dart';
import 'package:feijian/src/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 一键更新：本机的假网站发一个假的新版，看下载、核对、解开、接着等换、换上、换不成退回去。
/// 真的 Windows 换法（新版的 feijian.exe 来换）在打好的包上试，见 tools/update_test.md。
void main() {
  late Directory tmp;
  late HttpServer server;
  late AppSettings settings;
  late List<int> zip;
  late AppUpdater updater;
  late String app;
  String? shaOverride;
  var status = 200;
  Completer<void>? hold;
  // 小包：没有时只发整包。
  List<int>? patch;
  var patchStatus = 200, withFull = true;
  // 小包那边断几次（连上就断，像服务器或者路上出了问题）。
  var patchDrops = 0;
  var patchFrom = ['5.4.0', '5.5.0'];
  final asked = <String>[];

  Map<String, Object?> versionFile({String latest = '5.6.0'}) => {
    'format': 'feijian-version/0.1',
    'latest': latest,
    'notes': ['进度条的数字和紫色对得上了', '运镜读不了文件时，说明不挡按钮'],
    'platforms': {
      AppUpdate.currentPlatform(): {
        if (withFull)
          'package': {
            'url': 'http://127.0.0.1:${server.port}/${Uri.encodeComponent('非丨剪')}.zip',
            'size': zip.length,
            'sha256': shaOverride ?? sha256.convert(zip).toString(),
          },
        if (patch case final small?)
          'patch': {
            'url': 'http://127.0.0.1:${server.port}/patch.zip',
            'size': small.length,
            'sha256': sha256.convert(small).toString(),
            'from': patchFrom,
          },
      },
    },
  };

  /// 一个假的非剪，[mark] 用来分清新旧。
  Future<String> fakeApp(String dir, String mark) async {
    if (Platform.isWindows) {
      final root = p.join(dir, '非丨剪');
      File(p.join(root, 'feijian.exe'))
        ..createSync(recursive: true)
        ..writeAsStringSync(mark);
      File(p.join(root, 'data', 'app.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync(mark);
      File(p.join(root, 'ffmpeg.exe')).writeAsStringSync('每版都一样' * 1000);
      File(p.join(root, 'data', '说明.txt')).writeAsStringSync('也一样');
      return root;
    }
    final root = p.join(dir, 'feijian.app');
    Directory(p.join(root, 'Contents', 'MacOS')).createSync(recursive: true);
    Directory(p.join(root, 'Contents', 'Resources')).createSync(recursive: true);
    File(p.join(root, 'Contents', 'Resources', 'mark.txt')).writeAsStringSync(mark);
    File(p.join(root, 'Contents', 'Info.plist')).writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>feijian</string>
<key>CFBundleIdentifier</key><string>com.feige177.feijian.test</string></dict></plist>''');
    File('/usr/bin/true').copySync(p.join(root, 'Contents', 'MacOS', 'feijian'));
    File('/usr/bin/false').copySync(p.join(root, 'Contents', 'MacOS', 'ffmpeg'));
    File(p.join(root, 'Contents', 'Resources', '说明.txt')).writeAsStringSync('每版都一样' * 1000);
    Link(p.join(root, 'Contents', 'Resources', '快捷.txt')).createSync('mark.txt');
    final r = await Process.run('codesign', ['--force', '--sign', '-', root]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return root;
  }

  String markOf(String root) =>
      File(Platform.isWindows ? p.join(root, 'data', 'app.so') : p.join(root, 'Contents', 'Resources', 'mark.txt'))
          .readAsStringSync();

  String fixedOf(String root) =>
      p.join(root, Platform.isWindows ? 'ffmpeg.exe' : p.join('Contents', 'Resources', '说明.txt'));

  /// 软件里的每一样：位置 → 内容（快捷方式是它指向哪）和能不能执行。
  Map<String, String> contentOf(String root) => {
    for (final f in Directory(root).listSync(recursive: true, followLinks: false))
      if (f is! Directory)
        p.relative(f.path, from: root).replaceAll(r'\', '/'): f is Link
            ? '→ ${f.targetSync()}'
            : '${sha256.convert((f as File).readAsBytesSync())} ${Platform.isWindows ? 0 : f.statSync().mode & 0x49}',
  };

  /// 照 tools/version_json.py 的格式打小包：[fresh] 的清单，加上和 [old] 不一样的文件。
  List<int> makePatch(String old, String fresh, {String version = '5.6.0', String? badPath}) {
    final before = contentOf(old), files = <Map<String, Object?>>[], out = Archive();
    contentOf(fresh).forEach((path, content) {
      if (content.startsWith('→ ')) return files.add({'path': path, 'link': content.substring(2)});
      final bytes = File(p.joinAll([fresh, ...path.split('/')])).readAsBytesSync(), sha = content.split(' ').first;
      files.add({'path': path, 'size': bytes.length, 'sha256': sha, if (!content.endsWith(' 0')) 'x': true});
      if (before[path] != content) out.add(ArchiveFile.bytes('files/$sha', bytes));
    });
    if (badPath != null) files.add({...files.firstWhere((f) => f['link'] == null), 'path': badPath});
    final manifest = utf8.encode(jsonEncode({'format': 'feijian-update/0.1', 'version': version, 'files': files}));
    out.add(ArchiveFile.bytes('manifest.json', manifest));
    return ZipEncoder().encode(out);
  }

  String freshApp() => p.join(tmp.path, '新版来源', Platform.isWindows ? '非丨剪' : 'feijian.app');

  Future<AppUpdate> checked({String current = '5.5.0'}) async {
    final u = AppUpdate(
      currentVersion: current,
      settings: settings,
      url: 'http://127.0.0.1:${server.port}/version.json',
    );
    await u.check();
    return u;
  }

  AppUpdater make(AppUpdate u, {InstallTarget? target}) =>
      AppUpdater(u, target: target ?? InstallTarget(app), staging: Directory(p.join(tmp.path, '放新版')))
        // 开发机上真开着的那几份不要动。
        ..dismissAgents = () async {};

  setUpAll(() => HttpOverrides.global = null);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('feijian 更新_');
    settings = AppSettings(File(p.join(tmp.path, 'settings.json')));
    shaOverride = null;
    status = 200;
    hold = null;
    patch = null;
    patchStatus = 200;
    patchDrops = 0;
    withFull = true;
    AppUpdater.retryAfter = const Duration(milliseconds: 50);
    patchFrom = ['5.4.0', '5.5.0'];
    asked.clear();
    app = await fakeApp(p.join(tmp.path, '装在 这里'), '旧');
    final fresh = await fakeApp(p.join(tmp.path, '新版来源'), '新');
    final file = p.join(tmp.path, 'new.zip');
    if (Platform.isMacOS) {
      final r = await Process.run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', fresh, file]);
      expect(r.exitCode, 0);
    } else {
      await ZipFileEncoder().zipDirectory(Directory(fresh), filename: file);
      // zipDirectory 不带最外面那层文件夹；正式的包带，两种都要认。
    }
    zip = File(file).readAsBytesSync();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (req.uri.path.endsWith('.json')) {
        req.response.write(jsonEncode(versionFile()));
      } else {
        final small = req.uri.path == '/patch.zip';
        asked.add(small ? '小包' : '整包');
        if (small && patchDrops > 0) {
          patchDrops--;
          return (await req.response.detachSocket(writeHeaders: false)).destroy();
        }
        final body = small ? patch! : zip;
        req.response.statusCode = small ? patchStatus : status;
        req.response.contentLength = body.length;
        req.response.bufferOutput = false;
        req.response.add(body.sublist(0, body.length ~/ 2));
        await req.response.flush();
        await hold?.future;
        req.response.add(body.sublist(body.length ~/ 2));
      }
      try {
        await req.response.close();
      } catch (_) {}
    });
  });

  tearDown(() async {
    updater.dispose();
    if (!(hold?.isCompleted ?? true)) hold!.complete();
    await server.close(force: true);
    for (var i = 0; ; i++) {
      try {
        return tmp.deleteSync(recursive: true);
      } on FileSystemException {
        if (i == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('下载、核对、解开，写下等着换；重新打开软件接着等换；旧的没动', () async {
    updater = make(await checked());
    expect(updater.canInstall, isTrue);
    expect(updateHint(updater), '有新版本 5.6.0');
    final seen = <int>[];
    updater.addListener(() => seen.add(updater.percent));
    await updater.start();
    expect(updater.phase, UpdatePhase.ready, reason: updater.error);
    expect(seen.last, 100);
    expect(updateHint(updater), '新版下好了，退出时换');
    expect(markOf(app), '旧');
    expect(updater.staging.listSync().map((f) => p.basename(f.path)).toSet(), {'5.6.0', 'ready.json'});

    final again = make(await checked());
    await again.restore();
    expect((again.phase, again.stagedVersion), (UpdatePhase.ready, '5.6.0'));
    again.dispose();
    // 已经是新版了：剩下的清掉。
    final done = make(await checked(current: '5.6.0'));
    await done.restore();
    expect(done.phase, UpdatePhase.idle);
    expect(done.staging.existsSync(), isFalse);
    done.dispose();
  });

  test('核对不上、404、连不上：说明原因，不留东西，能重试', () async {
    shaOverride = 'b' * 64;
    updater = make(await checked());
    await updater.start();
    expect((updater.phase, updater.error), (UpdatePhase.failed, '下到的文件不完整'));
    expect(updater.staging.existsSync(), isFalse);
    expect(updateHint(updater), '有新版本 5.6.0');
    shaOverride = null;
    await updater.update.check();
    status = 404;
    await updater.start();
    expect(updater.error, '新版暂时下不了');
    status = 200;
    await updater.start();
    expect(updater.phase, UpdatePhase.ready);
  });

  test('传到一半断了：说网络断了', () async {
    updater = make(await checked());
    hold = Completer();
    final run = updater.start();
    while (updater.received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await server.close(force: true);
    await run;
    expect((updater.phase, updater.error), (UpdatePhase.failed, '网络断了'));
  });

  group('小包', () {
    setUp(() => patch = makePatch(app, freshApp()));

    test('只下小包，没改的从正在用的这份拷，拼出来和新版一模一样', () async {
      if (Platform.isMacOS) {
        // 从网上下载的软件带着这个标记，拼出来的新版不能带，不然系统又要拦一次。
        await Process.run('xattr', ['-r', '-w', 'com.apple.quarantine', '0083;0;Safari;', app]);
      }
      final before = contentOf(app);
      updater = make(await checked());
      expect(updater.total, patch!.length);
      var finishing = false;
      updater.addListener(() => finishing |= updater.finishing);
      await updater.start();
      expect(updater.phase, UpdatePhase.ready, reason: updater.error);
      expect(asked, ['小包']);
      expect(finishing, isTrue);
      expect(updater.staging.listSync().map((f) => p.basename(f.path)).toSet(), {'5.6.0', 'ready.json'});
      final root = p.join(updater.staging.path, '5.6.0', Platform.isWindows ? 'feijian' : 'feijian.app');
      expect(contentOf(root), contentOf(freshApp()));
      expect(contentOf(app), before, reason: '正在用的这份不能动');
      if (Platform.isMacOS) {
        expect((await Process.run('xattr', ['-r', root])).stdout, isNot(contains('quarantine')));
      }
    });

    test('隔着存下的检查结果，小包也还在', () async {
      (await checked()).dispose();
      final u = AppUpdate(
        currentVersion: '5.5.0',
        settings: settings,
        url: 'http://127.0.0.1:${server.port}/version.json',
      );
      await u.checkOnLaunch();
      updater = make(u);
      expect(updater.total, patch!.length);
      expect(u.info!.patch!.from, patchFrom);
    });

    test('正在用的这份被改过、小包没了、版本太老：自动改下整包', () async {
      File(fixedOf(app)).writeAsStringSync('被改过');
      updater = make(await checked());
      await updater.start();
      expect((updater.phase, asked.join(' ')), (UpdatePhase.ready, '小包 整包'));
      expect(updater.received, zip.length);

      asked.clear();
      patchStatus = 404;
      final again = make(await checked());
      await again.start();
      expect((again.phase, asked.join(' ')), (UpdatePhase.ready, '小包 整包'));
      // 这次运行里知道小包用不了了，不再白下一遍。
      asked.clear();
      await again.start();
      expect(asked, ['整包']);
      again.dispose();

      asked.clear();
      patchStatus = 200;
      final old = make(await checked(current: '5.3.0'));
      expect(old.total, zip.length);
      await old.start();
      expect((old.phase, asked.join(' ')), (UpdatePhase.ready, '整包'));
      old.dispose();
    });

    test('小包那边闪断一下：再试一次就好，不下整包', () async {
      patchDrops = 1;
      updater = make(await checked());
      await updater.start();
      expect((updater.phase, asked.join(' ')), (UpdatePhase.ready, '小包 小包'));
      expect(updater.received, patch!.length);
    });

    test('小包那边连不上：自动改下整包，窗口里说一声；下次还是先下小包', () async {
      patchDrops = 2;
      updater = make(await checked());
      final full = <bool>{}, sizes = <int>{};
      updater.addListener(() {
        if (updater.phase != UpdatePhase.downloading) return;
        full.add(updater.usingFull);
        sizes.add(updater.total);
      });
      await updater.start();
      expect((updater.phase, asked.join(' ')), (UpdatePhase.ready, '小包 小包 整包'), reason: updater.error);
      expect(full, {false, true});
      expect(sizes, {patch!.length, zip.length});
      expect((updater.received, updater.usingFull), (zip.length, false));
      final ready = jsonDecode(File(p.join(updater.staging.path, 'ready.json')).readAsStringSync()) as Map;
      expect(markOf(p.normalize(p.join(updater.staging.path, ready['root'] as String))), '新');

      asked.clear();
      await updater.start();
      expect((updater.phase, asked.join(' ')), (UpdatePhase.ready, '小包'));
    });

    test('小包那边连不上，等着再试时取消：马上停，不去下整包', () async {
      AppUpdater.retryAfter = const Duration(milliseconds: 300);
      patchDrops = 9;
      updater = make(await checked());
      final run = updater.start();
      while (asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      updater.cancel();
      await run;
      expect((updater.phase, asked.join(' ')), (UpdatePhase.idle, '小包'));
      expect(updater.staging.existsSync(), isFalse);
    });

    test('两边都连不上：说网络断了；重试还是先下小包', () async {
      hold = Completer();
      updater = make(await checked());
      final port = server.port, run = updater.start();
      while (updater.received == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await server.close(force: true);
      await run;
      expect((updater.phase, updater.error, asked.join(' ')), (UpdatePhase.failed, '网络断了', '小包'));
      expect(updater.total, patch!.length);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    });

    test('没有整包可退：说没成，只剩去网页下载', () async {
      withFull = false;
      File(fixedOf(app)).writeAsStringSync('被改过');
      updater = make(await checked());
      expect(updater.canInstall, isTrue);
      await updater.start();
      expect((updater.phase, updater.canInstall), (UpdatePhase.failed, false));
      expect(updater.staging.existsSync(), isFalse);
    });

    test('清单里有软件文件夹外面的位置、版本对不上：不认', () async {
      updater = make(await checked());
      Future<void> assemble(List<int> bytes) {
        final f = File(p.join(tmp.path, 'x.zip'))..writeAsBytesSync(bytes);
        return assembleFromPatch(zip: f.path, current: app, to: p.join(tmp.path, '拼', 'feijian.app'), version: '5.6.0');
      }

      for (final bad in ['../外面.txt', '/tmp/x', r'..\外面.txt', 'C:/x', 'a//b', '']) {
        await expectLater(
          assemble(makePatch(app, freshApp(), badPath: bad)),
          throwsA(isA<PatchMismatch>()),
          reason: bad,
        );
      }
      await expectLater(assemble(makePatch(app, freshApp(), version: '5.7.0')), throwsA(isA<PatchMismatch>()));
      expect(File(p.join(tmp.path, '外面.txt')).existsSync(), isFalse);
    });

    test('发版工具打出来的小包能用', () async {
      updater = make(await checked());
      final dir = p.join(tmp.path, '包'), out = p.join(tmp.path, '发版');
      Directory(dir).createSync();
      Future<String> pack(String from, String version) async {
        final to = p.join(dir, '非丨剪-$version-macos-M芯片.zip');
        await Process.run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', from, to]);
        return to;
      }

      final old = await pack(app, '5.5.0'), fresh = await pack(freshApp(), '5.6.0');
      File(p.join(tmp.path, 'keep.json'))
          .writeAsStringSync('{"platforms":{"windows":{"latest":"5.5.0"},"macos-intel":{"latest":"5.5.0"}}}');
      final r = await Process.run('python3', [
        p.join(Directory.current.parent.path, 'tools', 'version_json.py'),
        ...['--full-url', 'https://github.com/s840207702/feijian/releases/download/v5.6.0'],
        ...['--note', '一条', '--base', old, '--keep', p.join(tmp.path, 'keep.json'), '--out', out, fresh],
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final info = UpdateInfo.parse(
        jsonDecode(File(p.join(out, 'version.json')).readAsStringSync()),
        platform: 'macos',
      )!;
      expect(info.patch!.from, ['5.5.0']);
      expect(info.patch!.url, 'https://download.feige177.com/feijian/feijian-5.6.0-macos-arm64-update.zip');
      expect(
        info.package!.url,
        'https://github.com/s840207702/feijian/releases/download/v5.6.0/feijian-5.6.0-macos-arm64.zip',
      );
      expect(info.patch!.size, lessThan(info.package!.size));
      patch = File(p.join(out, '小包', 'feijian-5.6.0-macos-arm64-update.zip')).readAsBytesSync();
      updater.dispose();
      updater = make(await checked());
      await updater.start();
      expect((updater.phase, asked.join(' ')), (UpdatePhase.ready, '小包'), reason: updater.error);
      expect(contentOf(p.join(updater.staging.path, '5.6.0', 'feijian.app')), contentOf(freshApp()));
    }, skip: Platform.isMacOS ? null : '发版在 Mac 上做');
  });

  test('软件的文件夹挪了地方：下好的还认得', () async {
    updater = make(await checked());
    await updater.start();
    final moved = updater.staging.renameSync(p.join(tmp.path, '挪过来'));
    final again = AppUpdater(updater.update, target: InstallTarget(app), staging: moved);
    await again.restore();
    expect(again.phase, UpdatePhase.ready);
    again.dispose();
  });

  test('下到一半取消：马上停，不留东西', () async {
    hold = Completer();
    updater = make(await checked());
    final run = updater.start();
    while (updater.received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(updateHint(updater), '新版下载中 ${updater.percent}%');
    updater.cancel();
    await run.timeout(const Duration(seconds: 3));
    expect(updater.phase, UpdatePhase.idle);
    expect(updater.staging.existsSync(), isFalse);
  });

  test('下好以后又出了更新的：旧一点的不要了', () async {
    updater = make(await checked());
    await updater.start();
    await settings.setString('update.cache', jsonEncode(versionFile(latest: '5.7.0')));
    final newer = AppUpdate(currentVersion: '5.5.0', settings: settings, url: updater.update.url);
    await newer.checkOnLaunch();
    final again = make(newer);
    await again.restore();
    expect(again.phase, UpdatePhase.idle);
    expect(again.staging.existsSync(), isFalse);
    again.dispose();
  });

  test('上次没换成：说一声，能重试', () async {
    updater = make(await checked());
    File(p.join(updater.staging.path, 'failed.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('data');
    await updater.restore();
    expect((updater.phase, updater.applyFailed), (UpdatePhase.failed, true));
    await updater.start();
    expect((updater.phase, updater.applyFailed), (UpdatePhase.ready, false));
  });

  test('找要换的位置：认准是自己的；没挪出“下载”的、写不进去的，改放“应用程序”', () async {
    updater = make(await checked());
    if (Platform.isWindows) {
      expect(InstallTarget.find(executable: p.join(app, 'feijian.exe'))!.path, app);
      expect(InstallTarget.find(executable: p.join(tmp.path, 'feijian.exe')), isNull);
      return;
    }
    final apps = Directory(p.join(tmp.path, '应用程序'))..createSync();
    InstallTarget? find(String app) => InstallTarget.find(
      executable: p.join(app, 'Contents', 'MacOS', 'feijian'),
      applications: ['/System', apps.path],
    );
    expect((find(app)!.path, find(app)!.moved), (app, false));
    final away = find('/private/var/folders/x/AppTranslocation/y/d/feijian.app')!;
    expect((away.path, away.moved), (p.join(apps.path, 'feijian.app'), true));
    expect(find('/System/feijian.app')!.moved, isTrue);
    expect(InstallTarget.find(executable: '/usr/local/bin/dart'), isNull);
  });

  group('macOS 换上新版', () {
    late Process running;
    late String stage, fresh;

    setUp(() async {
      if (!Platform.isMacOS) return;
      running = await Process.start('/bin/sleep', ['30']);
      stage = p.join(tmp.path, '放新版');
      fresh = p.join(stage, '5.6.0', 'feijian.app');
      Directory(p.dirname(fresh)).createSync(recursive: true);
      await Process.run('ditto', [p.join(tmp.path, '新版来源', 'feijian.app'), fresh]);
      updater = make(await checked());
    });

    Future<int> apply() async {
      final r = Process.run('/bin/sh', ['-c', macApplyScript, 'x', '${running.pid}', app, fresh, stage, '0']);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(markOf(app), '旧', reason: '软件还没退出，不能动');
      running.kill();
      // 子进程退出后要有人收，不然 kill -0 一直当它还在。
      await running.exitCode;
      return (await r).exitCode;
    }

    test('等软件退出后换上，旁边不留东西', () async {
      expect(await apply(), 0);
      expect(markOf(app), '新');
      expect(Directory(stage).existsSync(), isFalse);
      expect(Directory(p.dirname(app)).listSync().length, 1);
      expect((await Process.run('codesign', ['--verify', '--deep', '--strict', app])).exitCode, 0);
    });

    test('从软件里交出去：干活的不算软件的子进程（不会跟着软件一起被关），退出后换上', () async {
      Directory(stage).deleteSync(recursive: true);
      await updater.start();
      expect(updater.phase, UpdatePhase.ready, reason: updater.error);
      updater.oldPid = running.pid;
      expect(await updater.applyOnExit(), isTrue);
      final ps = (await Process.run('ps', ['-axo', 'ppid=,pgid=,args='])).stdout as String;
      final mine = (await Process.run('ps', ['-o', 'pgid=', '-p', '$pid'])).stdout.toString().trim();
      final helper = ps.split('\n').firstWhere((l) => l.contains('feijian-update ${running.pid} ')).trim();
      final ids = helper.split(RegExp(r'\s+'));
      expect(ids[0], '1');
      expect(ids[1], isNot(mine));
      expect(markOf(app), '旧');
      running.kill();
      await running.exitCode;
      for (var i = 0; i < 100 && Directory(stage).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(markOf(app), '新');
    });

    test('新版不见了：旧的原样还在，记下没换成', () async {
      Directory(fresh).deleteSync(recursive: true);
      expect(await apply(), 1);
      expect(markOf(app), '旧');
      expect(File(p.join(stage, 'failed.txt')).existsSync(), isTrue);
      expect(Directory(p.dirname(app)).listSync().length, 1);
    });

    test('“应用程序”里还没有：直接放进去', () async {
      final first = app;
      app = p.join(tmp.path, '应用程序', 'feijian.app');
      Directory(p.dirname(app)).createSync();
      final r = Process.run('/bin/sh', ['-c', macApplyScript, 'x', '${running.pid}', app, fresh, stage, '0']);
      running.kill();
      await running.exitCode;
      expect((await r).exitCode, 0);
      expect((markOf(app), markOf(first)), ('新', '旧'));
    });
  }, skip: Platform.isMacOS ? null : '只有 macOS 用 sh 换');

  test('下得太慢：过一会儿提示去网页；不慢了就收回', () async {
    AppUpdater.slowAfter = const Duration(milliseconds: 500);
    AppUpdater.slowLeft = Duration.zero;
    addTearDown(() {
      AppUpdater.slowAfter = const Duration(seconds: 15);
      AppUpdater.slowLeft = const Duration(minutes: 5);
    });
    hold = Completer();
    updater = make(await checked());
    final run = updater.start();
    expect(updater.slow, isFalse);
    while (!updater.slow) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(updater.phase, UpdatePhase.downloading);
    AppUpdater.slowLeft = const Duration(minutes: 5);
    while (updater.slow) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    hold!.complete();
    await run;
    expect((updater.phase, updater.slow), (UpdatePhase.ready, false));
  });

  testWidgets('更新窗口：发现、下载中、下好了、没下载下来是同一个窗口，大小不变', (tester) async {
    hold = Completer();
    await tester.runAsync(() async => updater = make(await checked()));
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: UpdateBadge(updater: updater),
          ),
        ),
      ),
    );
    Future<void> until(Finder f) async {
      for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(f, findsWidgets);
      await tester.pump(const Duration(milliseconds: 400));
    }

    Size size() => tester.getSize(find.byType(SingleChildScrollView).first);

    await tester.tap(find.text('新版本 5.6.0'));
    await tester.pumpAndSettle();
    expect(find.textContaining('换好后自动打开'), findsOneWidget);
    expect(find.text('跳过这个版本'), findsNothing);
    final first = size();
    await tester.tap(find.text('更新'));
    await until(find.text('正在下载 5.6.0'));
    expect(size(), first);
    // 太慢：说一声，“取消”换成“去网页下载”，窗口不跳；快起来就换回去。
    AppUpdater.slowAfter = AppUpdater.slowLeft = Duration.zero;
    for (var i = 0; i < 200 && !updater.slow; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump(const Duration(milliseconds: 400));
    AppUpdater.slowAfter = const Duration(seconds: 15);
    AppUpdater.slowLeft = const Duration(minutes: 5);
    expect(find.textContaining('去网页用网盘下'), findsOneWidget);
    expect(find.text('去网页下载'), findsOneWidget);
    expect(size(), first);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('后台下载'));
    await tester.pumpAndSettle();
    expect(find.text('正在下载 5.6.0'), findsNothing);
    await until(find.textContaining('正在下载'));
    // 点按钮开始的这次在假时钟里走不完：停掉，换成真的时间再下一遍。
    updater.cancel();
    await until(find.text('新版本 5.6.0'));
    hold!.complete();
    hold = null;
    await tester.pump();
    await tester.runAsync(updater.start);
    await until(find.text('下好了，退出时换'));
    await tester.tap(find.text('下好了，退出时换'));
    await tester.pumpAndSettle();
    expect(find.text('5.6.0 下好了'), findsOneWidget);
    expect(find.text('重新打开'), findsOneWidget);
    expect(size(), first);
    await tester.tap(find.text('退出时再换'));
    await tester.pumpAndSettle();

    // 没下下来
    await tester.runAsync(() async {
      status = 404;
      await updater.staging.delete(recursive: true);
      updater.dispose();
      updater = make(await checked());
      await updater.start();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: UpdateBadge(key: const ValueKey(2), updater: updater),
        ),
      ),
    );
    await tester.tap(find.text('新版本 5.6.0'));
    await tester.pumpAndSettle();
    expect(find.text('没下载下来'), findsOneWidget);
    expect(find.text('新版暂时下不了。现在的版本照常能用。'), findsOneWidget);
    expect(find.text('去网页下载'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(size(), first);
    expect(tester.takeException(), isNull);
  });
}
